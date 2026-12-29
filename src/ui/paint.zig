const std = @import("std");
const application = @import("application");

const core = @import("core");
const terminal = @import("terminal");

const attribute = @import("attribute.zig");
const Message = @import("Message.zig");
const role = @import("role.zig");
const testing = @import("testing.zig");

pub const frame_ms = 16;

const segment_length: usize = 6;
const segment_growth_delay_ticks: u64 = 31;
const segment_growth_interval_ticks: u64 = 6;

pub const NoticeStyle = struct {
    role: role.Name,
    prefix: []const u8 = "",

    pub const note: NoticeStyle = .{ .role = .user_note, .prefix = "→ " };

    pub fn of(severity: Message.Severity) NoticeStyle {
        return switch (severity) {
            .information => .{ .role = .accent, .prefix = "ℹ " },
            .warning => .{ .role = .warning, .prefix = "⚠ " },
            .failure => .{ .role = .@"error", .prefix = "⚠ " },
        };
    }

    pub fn transcript(
        self: *const NoticeStyle,
        gpa: std.mem.Allocator,
        options: *const struct { text: []const u8, link: ?Box.Range = null },
    ) error{OutOfMemory}!Raw {
        return .{
            .text = try std.mem.concat(gpa, u8, &.{ self.prefix, options.text }),
            .role = self.role,
            .style = if (options.link) |link| .{ .link = .{
                .start = self.prefix.len + link.start,
                .end = self.prefix.len + link.end,
            } } else .plain,
        };
    }
};

pub const separator = " \u{00B7} ";
pub const command_label = "Bash";
pub const task_label = "Task";
pub const purpose_lead = ": ";

const Row = struct { end: usize, next: usize };

const Overwide = enum { keep, drop };

const BoxRow = struct {
    content: []const u8,
    role: role.Name = .text,
};

pub const Mark = struct {
    start: usize,
    end: usize,
    role: role.Name,
    dim: bool = false,
    underline: bool = false,
};

pub const Look = struct {
    role: ?role.Name = null,
    url: ?[]const u8 = null,
    bold: bool = false,
    italic: bool = false,
    underline: bool = false,
    strike: bool = false,
};

pub const link_look: Look = .{ .role = .link, .underline = true };

pub const Placement = struct {
    sink: *terminal.View.Sink,
    id: usize,
    columns: usize,
    base: usize,
    skip: usize,
    rows_max: usize = std.math.maxInt(usize),

    pub fn begin(self: *const Placement, line: usize) bool {
        if (line < self.skip or line - self.skip >= self.rows_max) return false;
        self.sink.begin();
        return true;
    }

    pub fn end(self: *const Placement, line: usize) void {
        self.sink.end(.{ .id = self.id, .line = line });
    }
};

pub const Box = struct {
    text: []const u8,
    padded: bool = false,
    metadata: ?Metadata = null,
    purpose: ?Purpose = null,
    input: ?Input = null,

    pub const Range = struct { start: usize, end: usize };

    pub const Purpose = struct {
        label: []const u8,
        text: []const u8,

        pub fn leadColumns(self: *const Purpose) usize {
            return terminal.width.ofText(self.label) + purpose_lead.len;
        }
    };

    pub const Input = struct {
        start: usize,
        end: usize,
        kind: Kind = .command,

        pub const Kind = enum { command, prompt };
    };
};

pub const Metadata = struct {
    identity: Identity,
    fields: []const Field = &.{},

    pub const Identity = struct {
        end: usize,
        value: ?Box.Range = null,
        role: ?role.Name = null,
    };

    pub const Field = struct {
        end: usize,
        accent: ?Accent = null,

        pub const Accent = struct { start: usize, role: role.Name };
    };

    pub const Fields = struct {
        buffer: [4]Field = undefined,
        count: usize = 0,

        pub fn append(self: *Fields, field: Field) void {
            self.buffer[self.count] = field;
            self.count += 1;
        }

        pub fn items(self: *const Fields) []const Field {
            return self.buffer[0..self.count];
        }
    };
};

const BoxLines = struct {
    lines: std.mem.SplitIterator(u8, .scalar),
    offset: usize = 0,

    const Line = struct {
        text: []const u8,
        offset: usize,
    };

    fn init(body: *const Box) BoxLines {
        return .{ .lines = std.mem.splitScalar(u8, body.text, '\n') };
    }

    fn next(self: *BoxLines) ?Line {
        const source = self.lines.next() orelse return null;
        const offset = self.offset;
        self.offset += source.len + 1;
        return .{ .text = lineText(source), .offset = offset };
    }
};

const BoxWrap = struct {
    iterator: terminal.width.Wrapper,

    const Shown = struct { text: []const u8 };

    fn init(line: *const BoxLines.Line, room: usize) BoxWrap {
        return .{ .iterator = terminal.width.wrapper(line.text, room) };
    }

    fn next(self: *BoxWrap) ?Shown {
        const span = self.iterator.nextSpan() orelse return null;
        return .{ .text = terminal.width.rowText(self.iterator.text[span.start..span.end]) };
    }
};

fn inputContains(body: *const Box, offset: usize) bool {
    const input = body.input.?;
    if (offset < input.start or offset > input.end) return false;
    if (offset < input.end) return true;
    return input.start == input.end or body.text[input.end - 1] == '\n';
}

fn inputLastOffset(body: *const Box) usize {
    const input = body.input.?;
    const text = body.text[input.start..input.end];
    if (text.len == 0 or text[text.len - 1] == '\n') return input.end;
    const newline = std.mem.lastIndexOfScalar(u8, text, '\n') orelse return input.start;
    return input.start + newline + 1;
}

fn inputFence(kind: Box.Input.Kind) []const u8 {
    return switch (kind) {
        .command => "```bash",
        .prompt => "```text",
    };
}

pub const Activity = struct {
    tick: u64,
    progress_age_ticks: ?u64 = null,
};

pub const Animation = struct {
    tick: u64 = 0,
    progress_tick_last: u64 = 0,

    pub fn restart(self: *Animation) void {
        self.* = .{};
    }

    pub fn advance(self: *Animation) void {
        self.tick +%= 1;
    }

    pub fn markProgress(self: *Animation) void {
        self.progress_tick_last = self.tick;
    }

    pub fn activity(
        self: *const Animation,
        options: *const struct { grows: bool },
    ) Activity {
        return .{
            .tick = self.tick,
            .progress_age_ticks = if (options.grows) self.tick -% self.progress_tick_last else null,
        };
    }
};

const Cut = struct {
    kept: []const u8,
    shortened: bool,
    suffix: []const u8 = "",

    pub fn writeEllipsis(self: *const Cut, sink: *terminal.View.Sink) !void {
        if (self.shortened) try sink.text(ellipsis);
        try sink.text(self.suffix);
    }
};

pub const RenderOptions = struct {
    viewport_rows: usize,
    activity: ?Activity = null,
};

pub const Window = struct {
    scroll: usize = 0,

    pub const Extent = struct {
        body_rows: usize,
        viewport_rows: usize,
        rows_max: usize = std.math.maxInt(usize),

        fn edgeRows(self: *const Extent) usize {
            return if (self.rows_max > frame_edge_rows) frame_edge_rows else 0;
        }

        fn visibleRows(self: *const Extent) usize {
            const room = @max(self.rows_max - self.edgeRows(), 1);
            return @min(self.body_rows, bodyLimit(self.viewport_rows), room);
        }

        pub fn rows(self: *const Extent) usize {
            return self.edgeRows() + self.visibleRows();
        }
    };

    pub const Shown = struct {
        body_rows: usize,
        edges: bool,
        hidden_above: usize,
        hidden_below: usize,
    };

    pub fn follow(self: *Window, extent: *const Extent, row: usize) void {
        const visible = extent.visibleRows();
        if (row < self.scroll) self.scroll = row;
        if (row >= self.scroll + visible) self.scroll = row - visible + 1;
        self.scroll = @min(self.scroll, extent.body_rows - visible);
    }

    pub fn shown(self: Window, extent: *const Extent) Shown {
        const visible = extent.visibleRows();
        return .{
            .body_rows = visible,
            .edges = extent.edgeRows() > 0,
            .hidden_above = self.scroll,
            .hidden_below = extent.body_rows - self.scroll - visible,
        };
    }
};

const Framing = struct {
    body: []const u8,
    body_rows: usize,
    layout: union(enum) {
        words: []const role.Name,
        draft: struct {
            breaks: terminal.width.NativeRows.LineBreaks,
            measured: terminal.width.NativeRows.Measurement,
        },
    } = .{ .words = &.{} },
    edges: bool = true,
    hidden_above: usize = 0,
    hidden_below: usize = 0,
    marks: []const Mark = &.{},
    activity: ?Activity = null,
};

const FrameEdge = enum {
    top,
    bottom,

    fn arrow(self: FrameEdge) []const u8 {
        return switch (self) {
            .top => "↑",
            .bottom => "↓",
        };
    }
};

const Frame = struct {
    columns: usize,
    activity: ?Activity,
};

const FrameRange = struct { edge: FrameEdge, start: usize, end: usize };

const LabelOptions = struct { edge: FrameEdge, more: usize, columns: usize };

pub fn isBlank(text: []const u8) bool {
    return std.mem.findNone(u8, text, application.reference.blank_bytes) == null;
}

pub fn packRow(line: []const u8, room: usize, overwide: Overwide) Row {
    const separator_columns = terminal.width.ofText(separator);
    var index: usize = 0;
    var end: usize = 0;
    var columns: usize = 0;
    while (index < line.len) {
        const piece_end = std.mem.findPos(u8, line, index, separator) orelse line.len;
        const piece = line[index..piece_end];
        const lead = if (index == 0) 0 else separator_columns;
        const piece_columns = terminal.width.ofText(piece);
        if (columns + lead + piece_columns <= room) {
            columns += lead + piece_columns;
            end = piece_end;
            index = @min(piece_end + separator.len, line.len);
            continue;
        }
        if (index > 0) return .{ .end = end, .next = index };
        return .{
            .end = switch (overwide) {
                .keep => piece_end,
                .drop => 0,
            },
            .next = @min(piece_end + separator.len, line.len),
        };
    }
    return .{ .end = end, .next = line.len };
}

pub fn boxRows(body: *const Box, columns: usize) usize {
    var count: usize = if (body.padded) 2 else 0;
    const has_input = body.input != null;
    const last_input = if (has_input) inputLastOffset(body) else 0;
    var lines = BoxLines.init(body);
    while (lines.next()) |line| {
        if (line.offset == 0 and body.metadata != null) {
            count += if (body.purpose == null) 1 else 2;
            continue;
        }
        if (has_input and inputContains(body, line.offset)) {
            if (line.offset == body.input.?.start) count += 1;
            const raw: Raw = .{ .text = line.text, .role = .code };
            count += raw.rows(columns);
            if (line.offset == last_input) count += 1;
            continue;
        }
        var wrap = BoxWrap.init(&line, columns);
        while (wrap.next()) |_| count += 1;
    }
    return count;
}

fn identityCut(text: []const u8, identity: *const Metadata.Identity, columns: usize) Cut {
    const first = text[0..identity.end];
    if (identity.value) |value| {
        const prefix = first[0..value.start];
        const suffix = first[value.end..];
        const fixed_columns = terminal.width.ofText(prefix) + terminal.width.ofText(suffix);
        if (columns > fixed_columns) {
            const shown = cut(first[value.start..value.end], columns - fixed_columns);
            return .{
                .kept = first[0 .. value.start + shown.kept.len],
                .shortened = shown.shortened,
                .suffix = suffix,
            };
        }
    }
    return cut(first, columns);
}

pub fn writeOutcome(
    writer: *std.Io.Writer,
    status: @FieldType(application.Live.Call.Finished, "status"),
) std.Io.Writer.Error!role.Name {
    try writer.print(" ({t})", .{status});
    return switch (status) {
        .complete => .success,
        .partial, .canceled => .warning,
        .failed => .@"error",
    };
}

pub fn metadataFields(
    sink: *terminal.View.Sink,
    fields: []const Metadata.Field,
    options: *const struct { text: []const u8, start: usize, room: usize },
) !void {
    const text = options.text;
    var room = options.room;
    var start = options.start;
    for (fields) |field| {
        const width = terminal.width.ofText(text[start..field.end]);
        if (width > room) return;
        room -= width;
        defer start = field.end;
        const accent = field.accent orelse {
            try sink.text(text[start..field.end]);
            continue;
        };
        std.debug.assert(start <= accent.start and accent.start <= field.end);
        try sink.text(text[start..accent.start]);
        const accented: Cut = .{ .kept = text[accent.start..field.end], .shortened = false };
        try dimCut(sink, &accented, accent.role);
    }
}

pub fn purpose(sink: *terminal.View.Sink, body: *const Box.Purpose, options: *const struct {
    columns: usize,
    running: bool,
}) !void {
    const label = cut(body.label, options.columns);
    const room = options.columns -| body.leadColumns();
    const text = cut(body.text, room);
    const text_shown = room > 0 and (text.kept.len != 0 or !text.shortened);
    try role.apply(sink, if (options.running) .activity else .muted);
    try attribute.apply(sink, .dim);
    try sink.text(label.kept);
    try label.writeEllipsis(sink);
    if (text_shown) try sink.text(purpose_lead);
    try attribute.apply(sink, .reset);
    if (!text_shown) return;
    if (!options.running) try role.apply(sink, .muted);
    try sink.text(text.kept);
    try text.writeEllipsis(sink);
    try attribute.apply(sink, .reset);
}

fn dimCut(sink: *terminal.View.Sink, shown: *const Cut, maybe_name: ?role.Name) !void {
    if (maybe_name) |name| {
        try role.apply(sink, name);
        try attribute.apply(sink, .dim);
    }
    try sink.text(shown.kept);
    try shown.writeEllipsis(sink);
    if (maybe_name == null) return;
    try attribute.apply(sink, .reset);
    try role.apply(sink, .muted);
}

pub const ellipsis = "…";

pub fn cut(text: []const u8, columns_max: usize) Cut {
    const shown = terminal.width.truncate(text, columns_max);
    if (shown.len == text.len and terminal.width.ofText(shown) <= columns_max)
        return .{ .kept = shown, .shortened = false };
    const room = columns_max -| 1;
    const kept = terminal.width.truncate(text, room);
    if (terminal.width.ofText(kept) > room) return .{ .kept = "", .shortened = true };
    return .{ .kept = kept, .shortened = true };
}

fn lineText(line: []const u8) []const u8 {
    return std.mem.trimEnd(u8, line, "\r");
}

fn linkedText(sink: *terminal.View.Sink, base: role.Name, body: *const struct {
    text: []const u8,
    row: Box.Range,
    link: Box.Range,
}) !void {
    const text = body.text;
    const row = body.row;
    const link = body.link;
    const link_start = std.math.clamp(link.start, row.start, row.end);
    const link_end = std.math.clamp(link.end, link_start, row.end);
    try sink.text(text[row.start..link_start]);
    if (link_start < link_end) {
        var look = link_look;
        look.url = text[link.start..link.end];
        try styled(sink, &look, text[link_start..link_end]);
        try role.apply(sink, base);
    }
    try sink.text(text[link_end..row.end]);
}

pub const Raw = struct {
    text: []const u8,
    role: role.Name = .text,
    style: union(enum) { plain, italic, marks: []const Mark, link: Box.Range } = .plain,

    pub fn rows(self: *const Raw, columns: usize) usize {
        var iterator = terminal.width.NativeRows.init(self.text, columns);
        var count: usize = 0;
        while (iterator.next() != null) count += 1;
        return count;
    }

    pub fn render(self: *const Raw, placement: *const Placement) !void {
        var iterator = terminal.width.NativeRows.init(self.text, placement.columns);
        const sink = placement.sink;
        var line = placement.base;
        while (iterator.next()) |row| : (line += 1) {
            if (!placement.begin(line)) continue;
            sink.nativeRow(row.continued);
            if (row.text.len > 0) {
                try role.apply(sink, self.role);
                switch (self.style) {
                    .plain => try sink.text(row.text),
                    .italic => {
                        try attribute.apply(sink, .italic);
                        try sink.text(row.text);
                    },
                    .marks => |marks| try markedText(sink, row.text, &.{
                        .offset = row.start,
                        .role = self.role,
                        .marks = marks,
                    }),
                    .link => |link| try linkedText(sink, self.role, &.{
                        .text = self.text,
                        .row = .{ .start = row.start, .end = row.start + row.text.len },
                        .link = link,
                    }),
                }
                if (role.paints(self.role) or self.style == .italic)
                    try attribute.apply(sink, .reset);
            }
            placement.end(line);
        }
    }
};

pub fn metadataMarks(
    gpa: std.mem.Allocator,
    metadata: *const Metadata,
) error{OutOfMemory}!std.ArrayList(Mark) {
    var marks: std.ArrayList(Mark) = .empty;
    errdefer marks.deinit(gpa);
    const identity = &metadata.identity;
    if (identity.role) |name|
        try marks.append(gpa, .{ .start = 0, .end = identity.end, .role = name, .dim = true });
    for (metadata.fields) |field| {
        const accent = field.accent orelse continue;
        try marks.append(gpa, .{
            .start = accent.start,
            .end = field.end,
            .role = accent.role,
            .dim = true,
        });
    }
    return marks;
}

pub fn styled(sink: *terminal.View.Sink, look: *const Look, bytes: []const u8) !void {
    const name = look.role orelse .text;
    const emphasized = look.bold;
    const emphasis_carries_underline = emphasized and name == .muted and look.underline;
    try role.apply(sink, name);
    if (emphasized) try attribute.emphasize(sink, name, look.underline);
    if (look.italic) try attribute.apply(sink, .italic);
    if (look.underline and !emphasis_carries_underline) try attribute.apply(sink, .underline);
    if (look.strike) try attribute.apply(sink, .strikethrough);
    if (look.url) |url| try sink.linkSet(url);
    try sink.text(bytes);
    try sink.linkReset();
    if (role.paints(name) or emphasized or look.italic or look.underline or look.strike) {
        try attribute.apply(sink, .reset);
    }
}

pub fn headCut(text: []const u8, columns_max: usize) Cut {
    const line_end = std.mem.findScalar(u8, text, '\n') orelse text.len;
    const line = lineText(text[0..line_end]);
    if (line_end == text.len) return cut(line, columns_max);
    return .{ .kept = terminal.width.truncate(line, columns_max -| 1), .shortened = true };
}

pub fn notice(placement: *const Placement, style: *const NoticeStyle, text: []const u8) !void {
    if (!placement.begin(placement.base)) return;
    const sink = placement.sink;
    const columns = placement.columns;
    const label = terminal.width.truncate(style.prefix, columns);
    const room = columns -| terminal.width.ofText(label);
    const shown = headCut(text, room);
    const filled = room == 0 and shown.shortened;
    try role.apply(sink, style.role);
    try sink.text(if (filled) terminal.width.truncate(label, columns -| 1) else label);
    try sink.text(shown.kept);
    try shown.writeEllipsis(sink);
    try attribute.apply(sink, .reset);
    placement.end(placement.base);
}

pub fn box(placement: *const Placement, name: role.Name, body: *const Box) !void {
    var line = placement.base;
    if (body.padded) try boxEdge(placement, &line, name);
    const plain = body.metadata != null;
    const base_role: role.Name = if (plain) .muted else name;
    const has_input = body.input != null;
    const last_input = if (has_input) inputLastOffset(body) else 0;
    var lines = BoxLines.init(body);
    while (lines.next()) |source| {
        if (source.offset == 0) {
            if (body.metadata) |*metadata| {
                try metadataRow(placement, &line, metadata, source.text);
                if (body.purpose) |*shown| try purposeRow(placement, &line, shown);
                continue;
            }
        }
        if (has_input and inputContains(body, source.offset)) {
            const input = body.input.?;
            if (source.offset == input.start)
                try inputFenceRow(placement, &line, inputFence(input.kind));
            try inputRawRow(placement, &line, source.text);
            if (source.offset == last_input) try inputFenceRow(placement, &line, "```");
            continue;
        }
        var wrap = BoxWrap.init(&source, placement.columns);
        while (wrap.next()) |shown| {
            try boxRow(placement, &line, &.{
                .content = shown.text,
                .role = if (plain) .muted else base_role,
            });
        }
    }
    if (body.padded) try boxEdge(placement, &line, name);
}

fn boxEdge(placement: *const Placement, line: *usize, name: role.Name) !void {
    defer line.* += 1;
    if (!placement.begin(line.*)) return;
    try role.apply(placement.sink, name);
    try placement.sink.spaces(placement.columns);
    try attribute.apply(placement.sink, .reset);
    placement.end(line.*);
}

fn boxRow(placement: *const Placement, line: *usize, row: *const BoxRow) !void {
    defer line.* += 1;
    if (!placement.begin(line.*)) return;
    const sink = placement.sink;
    try role.apply(sink, row.role);
    try sink.text(terminal.width.truncate(row.content, placement.columns));
    try sink.spaces(placement.columns -| sink.columns_written);
    try attribute.apply(sink, .reset);
    placement.end(line.*);
}

fn inputRawRow(placement: *const Placement, line: *usize, text: []const u8) !void {
    const raw: Raw = .{ .text = text, .role = .code };
    const count = raw.rows(placement.columns);
    var native = placement.*;
    native.base = line.*;
    try raw.render(&native);
    line.* += count;
}

fn inputFenceRow(placement: *const Placement, line: *usize, text: []const u8) !void {
    defer line.* += 1;
    if (!placement.begin(line.*)) return;
    const sink = placement.sink;
    const content = cut(text, placement.columns);
    try role.apply(sink, .muted);
    try sink.text(content.kept);
    try content.writeEllipsis(sink);
    try attribute.apply(sink, .reset);
    placement.end(line.*);
}

fn metadataRow(
    placement: *const Placement,
    line: *usize,
    metadata: *const Metadata,
    text: []const u8,
) !void {
    defer line.* += 1;
    if (!placement.begin(line.*)) return;
    const sink = placement.sink;
    try role.apply(sink, .muted);
    const identity = &metadata.identity;
    const width = terminal.width.ofText(text[0..identity.end]);
    const shown: Cut = if (width > placement.columns)
        identityCut(text, identity, placement.columns)
    else
        .{ .kept = text[0..identity.end], .shortened = false };
    try dimCut(sink, &shown, identity.role);
    if (width <= placement.columns) try metadataFields(sink, metadata.fields, &.{
        .text = text,
        .start = identity.end,
        .room = placement.columns - width,
    });
    try sink.spaces(placement.columns -| sink.columns_written);
    try attribute.apply(sink, .reset);
    placement.end(line.*);
}

fn purposeRow(placement: *const Placement, line: *usize, body: *const Box.Purpose) !void {
    defer line.* += 1;
    if (!placement.begin(line.*)) return;
    try purpose(placement.sink, body, &.{ .columns = placement.columns, .running = false });
    placement.end(line.*);
}

pub const frame_edge_rows = 2;
const label_lead_columns = 3;

fn bodyLimit(viewport_rows: usize) usize {
    return @min(@max(@divFloor(viewport_rows, 4) + 1, 5), 15);
}

pub fn framed(placement: *const Placement, framing: *const Framing) !void {
    const frame: Frame = .{
        .columns = placement.columns,
        .activity = framing.activity,
    };
    var line = placement.base;
    if (framing.edges) try frameEdgeRow(placement, &frame, &line, .top, framing.hidden_above);
    const sink = placement.sink;
    switch (framing.layout) {
        .draft => |*draft| {
            var iterator = terminal.width.NativeRows.init(framing.body, placement.columns);
            iterator.breaks = draft.breaks;
            for (0..framing.hidden_above) |_| _ = iterator.next() orelse unreachable;
            for (0..framing.body_rows) |index| {
                defer line += 1;
                const next = iterator.next();
                if (!placement.begin(line)) continue;
                const source = framing.hidden_above + index;
                const active = source == draft.measured.caret.row;
                if (next) |*row| {
                    sink.nativeRow(index > 0 and row.continued);
                    const margin = if (active) draft.measured.margin_start else null;
                    try draftText(sink, row, framing.marks, margin);
                } else std.debug.assert(active and source == draft.measured.rows);
                if (active) sink.setCaret(draft.measured.caret.column);
                placement.end(line);
            }
        },
        .words => |roles| {
            var iterator = terminal.width.wrapper(framing.body, placement.columns);
            var previous_end: usize = 0;
            var source_line: usize = 0;
            for (0..framing.hidden_above + framing.body_rows) |index| {
                const span = iterator.nextSpan() orelse unreachable;
                if (span.start > previous_end) source_line += 1;
                previous_end = span.end;
                if (index < framing.hidden_above) continue;
                defer line += 1;
                if (!placement.begin(line)) continue;
                const name = if (source_line < roles.len) roles[source_line] else null;
                if (name) |value| try role.apply(sink, value);
                const content = terminal.width.rowText(framing.body[span.start..span.end]);
                try markedText(sink, content, &.{
                    .offset = span.start,
                    .role = name,
                    .marks = framing.marks,
                });
                if (name != null) try attribute.apply(sink, .reset);
                placement.end(line);
            }
        },
    }
    if (framing.edges) try frameEdgeRow(placement, &frame, &line, .bottom, framing.hidden_below);
}

fn draftText(
    sink: *terminal.View.Sink,
    row: *const terminal.width.NativeRows.Row,
    marks: []const Mark,
    margin_start: ?usize,
) !void {
    const end = if (margin_start) |start| start - row.start else row.text.len;
    try markedText(sink, row.text[0..end], &.{ .offset = row.start, .marks = marks });
    const start = margin_start orelse return;
    if (row.text[end] == '\t') try sink.spaces(sink.columns - 1 - sink.columns_written);
    try attribute.apply(sink, .underline);
    try markedText(sink, row.text[end..], &.{ .offset = start, .marks = marks });
    try attribute.apply(sink, .reset);
}

fn markedText(sink: *terminal.View.Sink, text: []const u8, options: *const struct {
    offset: usize = 0,
    role: ?role.Name = null,
    marks: []const Mark,
}) !void {
    var position: usize = 0;
    for (options.marks) |mark| {
        const start = @min(mark.start -| options.offset, text.len);
        const end = @min(mark.end -| options.offset, text.len);
        if (start == end) continue;
        std.debug.assert(start >= position);
        try sink.text(text[position..start]);
        try markStyle(sink, &mark);
        try sink.text(text[start..end]);
        try attribute.apply(sink, .reset);
        if (options.role) |name| try role.apply(sink, name);
        position = end;
    }
    try sink.text(text[position..]);
}

fn markStyle(sink: *terminal.View.Sink, mark: *const Mark) !void {
    try role.apply(sink, mark.role);
    if (mark.dim) try attribute.apply(sink, .dim);
    if (mark.underline) try attribute.apply(sink, .underline);
}

fn frameEdgeRow(
    placement: *const Placement,
    frame: *const Frame,
    line: *usize,
    edge: FrameEdge,
    more: usize,
) !void {
    defer line.* += 1;
    if (!placement.begin(line.*)) return;
    try frameEdgeCells(placement.sink, frame, edge, more);
    try attribute.apply(placement.sink, .reset);
    placement.end(line.*);
}

fn frameEdgeCells(
    sink: *terminal.View.Sink,
    frame: *const Frame,
    edge: FrameEdge,
    more: usize,
) !void {
    var buffer: [32]u8 = undefined;
    const maybe_label = moreLabel(&buffer, &.{
        .edge = edge,
        .more = more,
        .columns = frame.columns,
    });
    if (maybe_label) |label| {
        const label_end = labelColumns(label);
        try drawFrameRange(sink, frame, &.{
            .edge = edge,
            .start = 0,
            .end = label_lead_columns,
        });
        try role.apply(sink, .muted);
        try sink.text(" ");
        try sink.text(label);
        try sink.text(" ");
        try attribute.apply(sink, .reset);
        try drawFrameRange(sink, frame, &.{
            .edge = edge,
            .start = label_end,
            .end = frame.columns,
        });
    } else {
        try drawFrameRange(sink, frame, &.{
            .edge = edge,
            .start = 0,
            .end = frame.columns,
        });
    }
}

fn moreLabel(buffer: *[32]u8, options: *const LabelOptions) ?[]const u8 {
    if (options.more == 0) return null;
    const label = std.mem.print(buffer, "{s}{d}", .{
        options.edge.arrow(),
        options.more,
    }) catch return null;
    return if (labelFits(options.columns, label)) label else null;
}

fn labelColumns(label: []const u8) usize {
    return label_lead_columns + 1 + terminal.width.ofText(label) + 1;
}

fn labelFits(columns: usize, label: []const u8) bool {
    return columns > labelColumns(label);
}

fn drawFrameRange(
    sink: *terminal.View.Sink,
    frame: *const Frame,
    options: *const FrameRange,
) !void {
    std.debug.assert(options.start <= options.end and options.end <= frame.columns);
    var column = options.start;
    while (column < options.end) {
        const active = activityAt(frame, options.edge, column);
        var run_end = column + 1;
        while (run_end < options.end and
            activityAt(frame, options.edge, run_end) == active) : (run_end += 1)
        {}
        const count = run_end - column;
        if (active) {
            try role.apply(sink, .activity);
            try sink.repeat("━", count);
        } else {
            try role.apply(sink, .input_frame);
            try sink.repeat("─", count);
        }
        column = run_end;
    }
}

fn activityAt(frame: *const Frame, edge: FrameEdge, column: usize) bool {
    std.debug.assert(column < frame.columns);
    const activity = if (frame.activity) |*activity| activity else return false;
    return segmentCovers(activity, &.{
        .columns = frame.columns,
        .edge = edge,
        .column = column,
    });
}

fn segmentCovers(activity: *const Activity, cell: *const struct {
    columns: usize,
    edge: FrameEdge,
    column: usize,
}) bool {
    return trackCovers(activity, &.{
        .columns = cell.columns,
        .position = switch (cell.edge) {
            .top => cell.column,
            .bottom => 2 * cell.columns - 1 - cell.column,
        },
    });
}

fn trackCovers(activity: *const Activity, track: *const struct {
    columns: usize,
    position: usize,
}) bool {
    std.debug.assert(track.columns > 0);
    const track_columns = 2 * track.columns;
    const offset = trackLengthBase(track.columns) - 1;
    const head: usize = @intCast((activity.tick +% offset) % track_columns);
    const distance = if (head >= track.position)
        head - track.position
    else
        track_columns - (track.position - head);
    return distance < trackLength(activity.progress_age_ticks, track.columns);
}

fn trackLengthBase(columns: usize) usize {
    std.debug.assert(columns > 0);
    return @min(segment_length, columns);
}

fn trackLength(maybe_progress_age_ticks: ?u64, columns: usize) usize {
    const length_base = trackLengthBase(columns);
    const progress_age_ticks = maybe_progress_age_ticks orelse return length_base;
    if (progress_age_ticks < segment_growth_delay_ticks) return length_base;
    const growth_max: u64 = @intCast(columns - length_base);
    const growth_steps = 1 + @divFloor(
        progress_age_ticks - segment_growth_delay_ticks,
        segment_growth_interval_ticks,
    );
    return length_base + @as(usize, @intCast(@min(growth_steps, growth_max)));
}

fn expectToolRows(body: *const Box, columns: usize, expected: []const []const u8) !void {
    const gpa = std.testing.allocator;
    var rig: testing.Rig = undefined;
    rig.init(gpa);
    defer rig.deinit();
    const placement = try rig.begin(&.{ .columns = columns, .rows = 100 });
    try box(&placement, .text, body);
    const painted = try rig.painted();
    var emulator = try terminal.testing.Emulator.init(gpa, columns);
    defer emulator.deinit();
    emulator.resize(100);
    try emulator.feed(painted);
    try std.testing.expectEqual(expected.len + 1, emulator.document.items.len);
    for (expected, 0..) |expected_row, index| {
        const actual = try terminal.testing.plainText(
            gpa,
            emulator.document.items[index + 1].items,
        );
        defer gpa.free(actual);
        try std.testing.expectEqualStrings(expected_row, actual);
    }
    try std.testing.expectEqual(expected.len + 1, boxRows(body, columns));
    try std.testing.expectEqual(expected.len + 1, placement.sink.composed());
    try testing.expectHides(painted, &.{ "↪", "$ " });
}

test "tool input uses a fenced native block without a synthetic gutter" {
    const identity = "Tool: bash (complete)";
    const command = "abcdefghijkl";
    const body: Box = .{
        .text = identity ++ "\n" ++ command,
        .metadata = .{ .identity = .{ .end = identity.len, .role = .success } },
        .input = .{ .start = identity.len + 1, .end = identity.len + 1 + command.len },
    };
    try expectToolRows(&body, 8, &.{ "```bash", "abcdefgh", "ijkl", "```" });
}

test "tool input keeps native rows and fences at narrow widths" {
    const identity = "Tool: bash (complete)";
    const command = "ab\ncd";
    const body: Box = .{
        .text = identity ++ "\n" ++ command,
        .metadata = .{ .identity = .{ .end = identity.len, .role = .success } },
        .input = .{ .start = identity.len + 1, .end = identity.len + 1 + command.len },
    };
    try expectToolRows(&body, 3, &.{ "``…", "ab", "cd", "```" });
    try expectToolRows(&body, 2, &.{ "`…", "ab", "cd", "`…" });
    try expectToolRows(&body, 1, &.{ "…", "a", "b", "c", "d", "…" });
}

test "command input keeps multiline source and following error rows" {
    const identity = "Tool: bash (complete)";
    const command = "git diff --check -- paint.zig\n  echo short";
    const body: Box = .{
        .text = identity ++ "\n" ++ command ++ "\nError: Drinky could not run the command.",
        .metadata = .{ .identity = .{ .end = identity.len, .role = .success } },
        .input = .{ .start = identity.len + 1, .end = identity.len + 1 + command.len },
    };
    try expectToolRows(&body, 20, &.{
        "```bash",
        "git diff --check -- ",
        "paint.zig",
        "  echo short",
        "```",
        "Error: Drinky could ",
        "not run the command.",
    });
}

test "prompt input uses a text fence and native rows" {
    const identity = "Tool: subagent (complete)";
    const prompt = "Review the stop of the group.\nChange no files.";
    const body: Box = .{
        .text = identity ++ "\n" ++ prompt,
        .metadata = .{ .identity = .{ .end = identity.len, .role = .success } },
        .input = .{
            .start = identity.len + 1,
            .end = identity.len + 1 + prompt.len,
            .kind = .prompt,
        },
    };
    try expectToolRows(&body, 20, &.{
        "```text",
        "Review the stop of t",
        "he group.",
        "Change no files.",
        "```",
    });
}

test "empty, tabbed, and Unicode tool input keep native rows" {
    const identity = "Tool: bash (complete)";
    const empty: Box = .{
        .text = identity ++ "\n",
        .metadata = .{ .identity = .{ .end = identity.len, .role = .success } },
        .input = .{ .start = identity.len + 1, .end = identity.len + 1 },
    };
    try expectToolRows(&empty, 20, &.{ "```bash", "", "```" });

    const prompt_identity = "Tool: subagent (complete)";
    const empty_prompt: Box = .{
        .text = prompt_identity ++ "\n",
        .metadata = .{ .identity = .{ .end = prompt_identity.len, .role = .success } },
        .input = .{
            .start = prompt_identity.len + 1,
            .end = prompt_identity.len + 1,
            .kind = .prompt,
        },
    };
    try expectToolRows(&empty_prompt, 20, &.{ "```text", "", "```" });

    const command = "a\tb\n你";
    const unicode: Box = .{
        .text = identity ++ "\n" ++ command,
        .metadata = .{ .identity = .{ .end = identity.len, .role = .success } },
        .input = .{ .start = identity.len + 1, .end = identity.len + 1 + command.len },
    };
    try expectToolRows(&unicode, 20, &.{ "```bash", "a       b", "你", "```" });

    const wide = "你x = 1;";
    const narrow: Box = .{
        .text = identity ++ "\n" ++ wide,
        .metadata = .{ .identity = .{ .end = identity.len, .role = .success } },
        .input = .{ .start = identity.len + 1, .end = identity.len + 1 + wide.len },
    };
    try expectToolRows(&narrow, 4, &.{ "```…", "你x ", "= 1;", "```" });
}

test "box rows preserve message whitespace, and padding adds a full-width role row on each side" {
    const user = comptime role.sequence(.user);
    const edge = user ++ core.text.repeat(" ", 20) ++ comptime attribute.sequence(.reset);
    for ([_]bool{ false, true }) |padded| {
        const body: Box = .{ .text = "first\n\nlast", .padded = padded };
        var rig: testing.Rig = undefined;
        rig.init(std.testing.allocator);
        defer rig.deinit();
        const placement = try rig.begin(&.{ .columns = 20, .rows = 10 });
        try box(&placement, .user, &body);
        const painted = try rig.painted();
        const rows: usize = if (padded) 5 else 3;
        try std.testing.expectEqual(rows, boxRows(&body, 20));
        try std.testing.expectEqual(rows, testing.paintedRows(painted));
        try testing.expectShows(try rig.plain(), &.{ "first", "last" });
        try testing.expectShows(painted, &.{user ++ "first" ++ core.text.repeat(" ", 15)});
        const first_end = std.mem.find(u8, painted, "\r\n").?;
        const last_start = std.mem.findLast(u8, painted, "\r\n").? + 2;
        try std.testing.expectEqual(padded, std.mem.endsWith(u8, painted[0..first_end], edge));
        try std.testing.expectEqual(padded, std.mem.startsWith(u8, painted[last_start..], edge));
    }
}

test "a box breaks its rows between words" {
    const gpa = std.testing.allocator;
    var rig: testing.Rig = undefined;
    rig.init(gpa);
    defer rig.deinit();

    const text = "one two three four five";
    const columns = 14;
    const placement = try rig.begin(&.{ .columns = columns, .rows = 8 });
    try box(&placement, .user, &.{ .text = text });

    const painted = try rig.painted();
    try std.testing.expectEqual(@as(usize, 2), boxRows(&.{ .text = text }, columns));
    try testing.expectShows(painted, &.{"one two three"});
    try testing.expectShows(painted, &.{"four five"});
}

test "a box row sheds the carriage return of a CRLF break" {
    const gpa = std.testing.allocator;
    var rig: testing.Rig = undefined;
    rig.init(gpa);
    defer rig.deinit();

    const columns = 20;
    const body: Box = .{ .text = "first line\r\nsecond line" };
    const placement = try rig.begin(&.{ .columns = columns, .rows = 8 });
    try box(&placement, .user, &body);

    const painted = try rig.painted();
    try std.testing.expectEqual(@as(usize, 2), boxRows(&body, columns));
    try testing.expectShows(painted, &.{"first line"});
    try testing.expectShows(painted, &.{"second line"});
    try testing.expectHides(painted, &.{"\u{FFFD}"});
}

test "a frame edge label reads as muted text between the frame glyphs" {
    const gpa = std.testing.allocator;
    const painted = try paintedFramed(gpa, 20, &.{
        .body = core.text.repeat("a\n", 3) ++ "x",
        .body_rows = 1,
        .hidden_above = 3,
    });
    defer gpa.free(painted);

    const label = comptime role.sequence(.muted) ++ " ↑3 \x1b[0m" ++
        role.sequence(.input_frame);
    try testing.expectShows(painted, &.{label});
}

test "a segment paints heavy glyphs in the activity role and emits no unused frame role" {
    const gpa = std.testing.allocator;
    const painted = try paintedFramed(gpa, 20, &.{
        .body = "x",
        .body_rows = 1,
        .activity = .{ .tick = 0 },
    });
    defer gpa.free(painted);

    const top = comptime role.sequence(.activity) ++ core.text.repeat("━", 6) ++
        role.sequence(.input_frame) ++ core.text.repeat("─", 14);
    try testing.expectShows(painted, &.{top});
    const unused = comptime role.sequence(.input_frame) ++ role.sequence(.activity);
    try testing.expectHides(painted, &.{unused});
}

test "a frame edge label resets faint before a segment that follows it" {
    const gpa = std.testing.allocator;
    const painted = try paintedFramed(gpa, 20, &.{
        .body = core.text.repeat("a\n", 3) ++ "x",
        .body_rows = 1,
        .hidden_above = 3,
        .activity = .{ .tick = 7 },
    });
    defer gpa.free(painted);

    const segment = comptime role.sequence(.muted) ++ " ↑3 \x1b[0m" ++
        role.sequence(.activity) ++ core.text.repeat("━", 6);
    try testing.expectShows(painted, &.{segment});
}

test "a segment moves one column per tick around both frame edges" {
    const cases = [_]struct {
        tick: u64,
        columns: usize,
        edges: [2][]const u8,
    }{
        .{ .tick = 0, .columns = 10, .edges = .{ "######----", "----------" } },
        .{ .tick = 7, .columns = 10, .edges = .{ "-------###", "-------###" } },
        .{ .tick = 17, .columns = 10, .edges = .{ "###-------", "###-------" } },
        .{ .tick = 0, .columns = 1, .edges = .{ "#", "-" } },
        .{ .tick = 1, .columns = 1, .edges = .{ "-", "#" } },
    };
    for (cases) |case| try expectCovered(&.{ .tick = case.tick }, case.columns, &case.edges);
}

fn expectCovered(
    activity: *const Activity,
    columns: usize,
    edges: *const [2][]const u8,
) !void {
    for ([_]FrameEdge{ .top, .bottom }, edges) |edge, expected| {
        var shown: [10]u8 = undefined;
        for (shown[0..columns], 0..) |*slot, column| {
            const covered = segmentCovers(activity, &.{
                .columns = columns,
                .edge = edge,
                .column = column,
            });
            slot.* = if (covered) '#' else '-';
        }
        try std.testing.expectEqualStrings(expected, shown[0..columns]);
    }
}

test "a quiet segment grows at its back up to one frame edge" {
    const cases = [_]struct {
        tick: u64,
        age_ticks: ?u64,
        columns: usize,
        edges: [2][]const u8,
    }{
        .{ .tick = 0, .age_ticks = null, .columns = 10, .edges = .{
            "######----",
            "----------",
        } },
        .{ .tick = 0, .age_ticks = 30, .columns = 10, .edges = .{
            "######----",
            "----------",
        } },
        .{ .tick = 0, .age_ticks = 31, .columns = 10, .edges = .{
            "######----",
            "#---------",
        } },
        .{ .tick = 0, .age_ticks = 36, .columns = 10, .edges = .{
            "######----",
            "#---------",
        } },
        .{ .tick = 0, .age_ticks = 37, .columns = 10, .edges = .{
            "######----",
            "##--------",
        } },
        .{ .tick = 7, .age_ticks = 37, .columns = 10, .edges = .{
            "-----#####",
            "-------###",
        } },
        .{ .tick = 0, .age_ticks = 1000, .columns = 10, .edges = .{
            "######----",
            "####------",
        } },
        .{ .tick = 0, .age_ticks = 1000, .columns = 4, .edges = .{
            "####",
            "----",
        } },
    };
    for (cases) |case| {
        try expectCovered(&.{
            .tick = case.tick,
            .progress_age_ticks = case.age_ticks,
        }, case.columns, &case.edges);
    }
}

fn paintedFramed(gpa: std.mem.Allocator, columns: usize, framing: *const Framing) ![]u8 {
    var rig: testing.Rig = undefined;
    rig.init(gpa);
    defer rig.deinit();
    const placement = try rig.begin(&.{ .columns = columns, .rows = 8 });
    try framed(&placement, framing);
    return gpa.dupe(u8, try rig.painted());
}

test "a framed row paints a mark in its role and keeps the rest plain" {
    const gpa = std.testing.allocator;
    const marker = "\u{200B}[Paste #1: 11 lines]\u{200B}";
    const body = "ab" ++ marker ++ "cd";
    const painted = try paintedFramed(gpa, 40, &.{
        .body = body,
        .body_rows = 1,
        .layout = .{ .draft = .{
            .breaks = .unicode,
            .measured = .{ .rows = 1, .caret = .{ .row = 0, .column = 0 } },
        } },
        .marks = &.{.{ .start = 2, .end = 2 + marker.len, .role = .accent }},
    });
    defer gpa.free(painted);
    const row = comptime "\r\nab" ++ role.sequence(.accent) ++ marker ++ "\x1b[0mcd\r\n";
    try testing.expectShows(painted, &.{row});
}

test "a picker mark keeps its role across word-wrapped rows" {
    const gpa = std.testing.allocator;
    const text = "Select a model";
    const painted = try paintedFramed(gpa, 12, &.{
        .body = text,
        .body_rows = 2,
        .marks = &.{.{ .start = 0, .end = text.len, .role = .muted }},
    });
    defer gpa.free(painted);
    const muted = comptime role.sequence(.muted);
    try testing.expectShows(painted, &.{
        "\r\n" ++ muted ++ "Select a\x1b[0m\r\n" ++ muted ++ "model\x1b[0m\r\n",
    });
}

test "a mark can underline without a link" {
    const gpa = std.testing.allocator;
    const painted = try paintedFramed(gpa, 40, &.{
        .body = "ab",
        .body_rows = 1,
        .marks = &.{.{ .start = 0, .end = 2, .role = .text, .underline = true }},
    });
    defer gpa.free(painted);
    const row = comptime "\r\n" ++ attribute.sequence(.underline) ++ "ab\x1b[0m\r\n";
    try testing.expectShows(painted, &.{row});
}

test "a line role resumes behind a mark" {
    const gpa = std.testing.allocator;
    const roles = [_]role.Name{.muted};
    const painted = try paintedFramed(gpa, 40, &.{
        .body = "ab[x]cd",
        .body_rows = 1,
        .layout = .{ .words = &roles },
        .marks = &.{.{ .start = 2, .end = 5, .role = .accent }},
    });
    defer gpa.free(painted);
    const row = comptime "\r\n" ++ role.sequence(.muted) ++ "ab" ++ role.sequence(.accent) ++
        "[x]\x1b[0m" ++ role.sequence(.muted) ++ "cd\x1b[0m\r\n";
    try testing.expectShows(painted, &.{row});
}

test "an overflow label shows the arrow and the count, and disappears when it does not fit" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { columns: usize, label: ?[]const u8 }{
        .{ .columns = 18, .label = "↑17" },
        .{ .columns = 9, .label = "↑17" },
        .{ .columns = 8, .label = null },
    };
    for (cases) |case| {
        const painted = try paintedFramed(gpa, case.columns, &.{
            .body = core.text.repeat("a\n", 17) ++ "x",
            .body_rows = 1,
            .hidden_above = 17,
        });
        defer gpa.free(painted);
        if (case.label) |label|
            try testing.expectShows(painted, &.{label})
        else
            try testing.expectHides(painted, &.{"↑"});
    }
}

fn expectCut(shown: *const Cut, kept: []const u8, shortened: bool) !void {
    try std.testing.expectEqualStrings(kept, shown.kept);
    try std.testing.expectEqual(shortened, shown.shortened);
}

test "a cut always leaves the mark a column of its own" {
    try expectCut(&cut("ab", 2), "ab", false);
    try expectCut(&cut("abc", 2), "a", true);
    try expectCut(&cut("\u{4F60}ab", 3), "\u{4F60}", true);
    try expectCut(&cut("\u{4F60}x", 2), "", true);
    try expectCut(&cut("\u{4F60}x", 1), "", true);
    for ([_][]const u8{ "abc", "\u{4F60}x", "a\u{4F60}b", "\u{4F60}\u{4F60}" }) |text| {
        for (1..6) |columns| {
            const shown = cut(text, columns);
            const columns_used = terminal.width.ofText(shown.kept) + @intFromBool(shown.shortened);
            try std.testing.expect(columns_used <= columns);
        }
    }
}

fn paintedNotice(
    gpa: std.mem.Allocator,
    style: *const NoticeStyle,
    text: []const u8,
    columns: usize,
) ![]u8 {
    var rig: testing.Rig = undefined;
    rig.init(gpa);
    defer rig.deinit();
    const placement = try rig.begin(&.{ .columns = columns, .rows = 100 });
    try notice(&placement, style, text);
    return terminal.testing.plainText(gpa, try rig.painted());
}

test "a status notice keeps one row and marks its cut" {
    const gpa = std.testing.allocator;
    const style: NoticeStyle = .{ .role = .muted };
    const text = "Drinky sends no message until the canceled turn ends.\nnot another row";

    const plain = try paintedNotice(gpa, &style, text, 16);
    defer gpa.free(plain);
    try std.testing.expectEqualStrings("Drinky sends no" ++ ellipsis, plain);

    const short = try paintedNotice(gpa, &style, "Esc: Cancel", 16);
    defer gpa.free(short);
    try std.testing.expectEqualStrings("Esc: Cancel", short);

    const dropped = try paintedNotice(gpa, &style, "boom\nmore", 16);
    defer gpa.free(dropped);
    try std.testing.expectEqualStrings("boom" ++ ellipsis, dropped);

    const wide = try paintedNotice(gpa, &style, "\u{4F60}x", 2);
    defer gpa.free(wide);
    try std.testing.expectEqualStrings(ellipsis, wide);

    const tagged: NoticeStyle = .{ .role = .@"error", .prefix = "Error: " };
    const filled = try paintedNotice(gpa, &tagged, "boom", 7);
    defer gpa.free(filled);
    try std.testing.expectEqualStrings("Error:" ++ ellipsis, filled);
    const fits = try paintedNotice(gpa, &tagged, "boom", 11);
    defer gpa.free(fits);
    try std.testing.expectEqualStrings("Error: boom", fits);
}

test "the body limit is a quarter of the viewport plus one, clamped to five and fifteen" {
    const cases = [_]struct { viewport_rows: usize, rows: usize }{
        .{ .viewport_rows = 0, .rows = 5 },
        .{ .viewport_rows = 19, .rows = 5 },
        .{ .viewport_rows = 20, .rows = 6 },
        .{ .viewport_rows = 23, .rows = 6 },
        .{ .viewport_rows = 24, .rows = 7 },
        .{ .viewport_rows = 56, .rows = 15 },
        .{ .viewport_rows = 200, .rows = 15 },
    };
    for (cases) |case| {
        const extent: Window.Extent = .{
            .body_rows = std.math.maxInt(usize),
            .viewport_rows = case.viewport_rows,
        };
        try std.testing.expectEqual(case.rows, extent.visibleRows());
    }
}
