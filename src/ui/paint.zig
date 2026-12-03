const std = @import("std");
const application = @import("application");

const core = @import("core");
const terminal = @import("terminal");

const attribute = @import("attribute.zig");
const Chomp = @import("Chomp.zig");
const Message = @import("Message.zig");
const role = @import("role.zig");
const testing = @import("testing.zig");

pub const frame_ms = 16;
pub const command_marker = "$ ";

const segment_length: usize = 6;
const segment_growth_delay_ticks: u64 = 31;
const segment_growth_interval_ticks: u64 = 6;

pub const NoticeStyle = struct {
    role: role.Name,
    prefix: []const u8 = "",
    fit: Fit = .{ .wrap = .{} },

    const Fit = union(enum) { wrap: Wrapped, head: ?Metadata };

    const Wrapped = struct { link: ?Box.Range = null };

    pub const note: NoticeStyle = .{
        .role = .user_note,
        .prefix = "→ ",
        .fit = .{ .head = null },
    };

    pub fn of(severity: Message.Severity) NoticeStyle {
        return switch (severity) {
            .information => .{ .role = .accent, .prefix = "ℹ " },
            .warning => .{ .role = .warning, .prefix = "⚠ " },
            .failure => .{ .role = .@"error", .prefix = "⚠ " },
        };
    }

    pub fn sourceAtRow(self: *const NoticeStyle, text: []const u8, options: *const struct {
        columns: usize,
        row: usize,
    }) usize {
        std.debug.assert(self.fit == .wrap);
        var wrap = noticeWrap(self, text, options.columns);
        var index: usize = 0;
        while (!wrap.done) : (index += 1) {
            const offset = if (index == 0) 0 else self.prefix.len + text.len - wrap.rest.len;
            _ = wrap.next() orelse break;
            if (index == options.row) return offset;
        }
        return self.prefix.len + text.len;
    }

    pub fn rowAtSource(self: *const NoticeStyle, text: []const u8, options: *const struct {
        columns: usize,
        source_offset: usize,
    }) usize {
        std.debug.assert(self.fit == .wrap);
        const target = @min(options.source_offset, self.prefix.len + text.len);
        var wrap = noticeWrap(self, text, options.columns);
        var result: usize = 0;
        var index: usize = 0;
        while (!wrap.done) : (index += 1) {
            const offset = if (index == 0) 0 else self.prefix.len + text.len - wrap.rest.len;
            _ = wrap.next() orelse break;
            if (offset > target) break;
            result = index;
        }
        return result;
    }
};

pub const separator = " \u{00B7} ";

pub const continuation_marker = "↪ ";

const Row = struct { end: usize, next: usize, shortened: bool = false };

const Overwide = enum { keep, drop, cut, wrap };

const Wrap = struct {
    rest: []const u8,
    columns: usize,
    lead: usize,
    legend: bool = false,
    fresh: bool = true,
    done: bool = false,

    fn next(self: *Wrap) ?Cut {
        if (self.done) return null;
        const lead = self.lead;
        self.lead = 0;
        if (lead > 0 and lead >= self.columns and self.rest.len > 0) {
            const break_at = std.mem.findScalar(u8, self.rest, '\n') orelse self.rest.len;
            if (break_at < self.rest.len and lineText(self.rest[0..break_at]).len == 0)
                self.rest = self.rest[break_at + 1 ..];
            return .{ .kept = "", .shortened = false };
        }
        const room = @max(self.columns -| lead, 1);
        const line_end = std.mem.findScalar(u8, self.rest, '\n') orelse self.rest.len;
        const line = lineText(self.rest[0..line_end]);
        if (self.fresh) self.legend = std.mem.find(u8, line, separator) != null;
        const row = packRow(line, room, if (self.legend) .cut else .wrap);
        self.fresh = row.next >= line.len;
        if (!self.fresh) {
            self.rest = self.rest[row.next..];
        } else if (line_end < self.rest.len) {
            self.rest = self.rest[line_end + 1 ..];
        } else {
            self.done = true;
        }
        return .{ .kept = terminal.width.rowText(line[0..row.end]), .shortened = row.shortened };
    }
};

const BoxRow = struct {
    content: []const u8,
    marker: []const u8 = "",
    role: role.Name = .text,
};

pub const Mark = struct {
    start: usize,
    end: usize,
    role: role.Name,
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
    input: ?Input = null,

    pub const Range = struct { start: usize, end: usize };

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
        detail: ?Box.Range = null,
        role: ?role.Name = null,
    };

    pub const Field = struct {
        end: usize,
        warning: bool = false,
    };

    fn fieldStart(self: *const Metadata, index: usize) usize {
        return if (index == 0) self.identity.end else self.fields[index - 1].end;
    }
};

const BoxLines = struct {
    lines: std.mem.SplitIterator(u8, .scalar),
    offset: usize = 0,
    input: ?Box.Input,

    const Line = struct {
        text: []const u8,
        offset: usize,
        lead: ?[]const u8,
    };

    fn init(body: *const Box) BoxLines {
        return .{
            .lines = std.mem.splitScalar(u8, body.text, '\n'),
            .input = body.input,
        };
    }

    fn next(self: *BoxLines) ?Line {
        const source = self.lines.next() orelse return null;
        const offset = self.offset;
        self.offset += source.len + 1;
        return .{ .text = lineText(source), .offset = offset, .lead = self.lead(offset) };
    }

    fn lead(self: *const BoxLines, offset: usize) ?[]const u8 {
        const input = self.input orelse return null;
        if (offset < input.start or offset > input.end) return null;
        if (offset > input.start) return input_indent;
        return switch (input.kind) {
            .command => command_marker,
            .prompt => input_indent,
        };
    }
};

const input_indent = "  ";

const BoxWrap = struct {
    iterator: terminal.width.Wrapper,
    lead: []const u8,
    marker: []const u8,

    const Shown = struct { marker: []const u8, text: []const u8 };

    fn init(line: *const BoxLines.Line, room: usize) BoxWrap {
        const lead = terminal.width.truncate(line.lead orelse "", room -| 1);
        const lead_columns = terminal.width.ofText(lead);
        return .{
            .iterator = terminal.width.wrapper(line.text, room - lead_columns),
            .lead = lead,
            .marker = terminal.width.truncate(continuation_marker, lead_columns),
        };
    }

    fn next(self: *BoxWrap) ?Shown {
        const span = self.iterator.nextSpan() orelse return null;
        return .{
            .marker = if (span.start == 0) self.lead else self.marker,
            .text = terminal.width.rowText(self.iterator.text[span.start..span.end]),
        };
    }
};

pub const Activity = struct {
    motion: Motion,

    pub const Motion = union(enum) {
        segment: Segment,
        chomp: *const Chomp,
    };

    pub const Segment = struct {
        style: Style,
        tick: u64,
        progress_age_ticks: ?u64 = null,

        pub const Style = enum { orbit, sweep };
    };
};

pub const Animation = union(enum) {
    segment: Segment,
    chomp: Chomp,

    pub const Segment = struct {
        style: Activity.Segment.Style,
        tick: u64 = 0,
        progress_tick_last: u64 = 0,
    };

    pub fn init(style: application.Settings.Animation, seed: u64) Animation {
        return switch (style) {
            .orbit => .{ .segment = .{ .style = .orbit } },
            .sweep => .{ .segment = .{ .style = .sweep } },
            .chomp => .{ .chomp = .init(seed) },
        };
    }

    pub fn restyle(self: *Animation, style: application.Settings.Animation, seed: u64) void {
        const current: application.Settings.Animation = switch (self.*) {
            .segment => |*segment| switch (segment.style) {
                .orbit => .orbit,
                .sweep => .sweep,
            },
            .chomp => .chomp,
        };
        if (current != style) self.* = .init(style, seed);
    }

    pub fn restart(self: *Animation) void {
        switch (self.*) {
            .segment => |*segment| segment.* = .{ .style = segment.style },
            .chomp => {},
        }
    }

    pub fn reset(self: *Animation) void {
        switch (self.*) {
            .segment => self.restart(),
            .chomp => |*chomp| chomp.reset(),
        }
    }

    pub fn fit(self: *Animation, layout: *const Chomp.Layout) void {
        switch (self.*) {
            .segment => {},
            .chomp => |*chomp| chomp.fit(layout),
        }
    }

    pub fn advance(self: *Animation) void {
        switch (self.*) {
            .segment => |*segment| segment.tick +%= 1,
            .chomp => |*chomp| chomp.advance(),
        }
    }

    pub fn markProgress(self: *Animation) void {
        switch (self.*) {
            .segment => |*segment| segment.progress_tick_last = segment.tick,
            .chomp => {},
        }
    }

    pub fn activity(
        self: *const Animation,
        options: *const struct { grows: bool },
    ) Activity {
        return .{
            .motion = switch (self.*) {
                .segment => |*segment| .{ .segment = .{
                    .style = segment.style,
                    .tick = segment.tick,
                    .progress_age_ticks = if (options.grows)
                        segment.tick -% segment.progress_tick_last
                    else
                        null,
                } },
                .chomp => |*chomp| .{ .chomp = chomp },
            },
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
        body_rows_max: usize = std.math.maxInt(usize),

        fn visibleRows(self: Extent) usize {
            return @min(self.body_rows, bodyLimit(self.viewport_rows), self.body_rows_max);
        }

        pub fn rows(self: Extent) usize {
            return frame_edge_rows + self.visibleRows();
        }
    };

    pub const Shown = struct {
        body_rows: usize,
        hidden_above: usize,
        hidden_below: usize,
    };

    pub fn follow(self: *Window, extent: Extent, row: usize) void {
        const visible = extent.visibleRows();
        if (row < self.scroll) self.scroll = row;
        if (row >= self.scroll + visible) self.scroll = row - visible + 1;
        self.scroll = @min(self.scroll, extent.body_rows - visible);
    }

    pub fn shown(self: Window, extent: Extent) Shown {
        const visible = extent.visibleRows();
        return .{
            .body_rows = visible,
            .hidden_above = self.scroll,
            .hidden_below = extent.body_rows - self.scroll - visible,
        };
    }
};

const Framing = struct {
    body: []const u8,
    body_rows: usize,
    edges: bool = true,
    caret: ?terminal.View.Caret = null,
    hidden_above: usize = 0,
    hidden_below: usize = 0,
    trailing_row: bool = false,
    line_roles: []const role.Name = &.{},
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

const FramedRow = struct {
    content: []const u8,
    offset: usize = 0,
    role: ?role.Name = null,
    marks: []const Mark = &.{},
};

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
        const behind = @min(piece_end + separator.len, line.len);
        switch (overwide) {
            .keep => return .{ .end = piece_end, .next = behind },
            .drop => return .{ .end = 0, .next = behind },
            .cut => {
                const shown = cut(piece, room);
                return .{ .end = shown.kept.len, .next = behind, .shortened = shown.shortened };
            },
            .wrap => {
                var iterator = terminal.width.wrapper(piece, room);
                const span = iterator.nextSpan().?;
                if (span.end == piece.len) return .{ .end = piece_end, .next = behind };
                return .{ .end = span.end, .next = span.end };
            },
        }
    }
    return .{ .end = end, .next = line.len };
}

pub fn noticeRows(style: *const NoticeStyle, text: []const u8, columns: usize) usize {
    switch (style.fit) {
        .wrap => {},
        .head => return 1,
    }
    var wrap = noticeWrap(style, text, columns);
    var count: usize = 0;
    while (wrap.next()) |_| count += 1;
    return count;
}

fn noticeWrap(style: *const NoticeStyle, text: []const u8, columns: usize) Wrap {
    return .{
        .rest = text,
        .columns = columns,
        .lead = terminal.width.ofText(terminal.width.truncate(style.prefix, columns)),
    };
}

pub fn boxRows(body: *const Box, columns: usize) usize {
    var count: usize = if (body.padded) 2 else 0;
    var lines = BoxLines.init(body);
    while (lines.next()) |line| {
        if (line.offset == 0 and body.metadata != null) {
            count += 1;
            continue;
        }
        var wrap = BoxWrap.init(&line, columns);
        while (wrap.next()) |_| count += 1;
    }
    return count;
}

const identity_bytes_max = 1024;

const Fitted = struct { whole: bool, kept: ?usize };

fn fitMetadata(text: []const u8, metadata: *const Metadata, columns: usize) Fitted {
    if (metadata.identity.detail == null) return .{
        .whole = true,
        .kept = keptFields(text, metadata, .{ .columns = columns, .whole = true }),
    };
    if (keptFields(text, metadata, .{ .columns = columns, .whole = true })) |kept| {
        if (metadata.fields.len == 0 or kept > 0) return .{ .whole = true, .kept = kept };
    }
    const reduced = keptFields(text, metadata, .{ .columns = columns, .whole = false }) orelse
        return .{ .whole = false, .kept = null };
    return .{ .whole = false, .kept = @min(reduced, 1) };
}

fn keptFields(text: []const u8, metadata: *const Metadata, options: struct {
    columns: usize,
    whole: bool,
}) ?usize {
    var buffer: [identity_bytes_max]u8 = undefined;
    const shown = shownIdentity(&buffer, text, &metadata.identity, options.whole);
    const identity_columns = terminal.width.ofText(shown.text);
    if (identity_columns > options.columns) return null;
    var room = options.columns - identity_columns;
    for (metadata.fields, 0..) |field, index| {
        const field_text = text[metadata.fieldStart(index)..field.end];
        const field_columns = terminal.width.ofText(field_text);
        if (field_columns > room) return index;
        room -= field_columns;
    }
    return metadata.fields.len;
}

const ShownIdentity = struct { text: []const u8, identity: Metadata.Identity };

fn shownIdentity(
    buffer: *[identity_bytes_max]u8,
    text: []const u8,
    identity: *const Metadata.Identity,
    whole: bool,
) ShownIdentity {
    const full: ShownIdentity = .{ .text = text[0..identity.end], .identity = identity.* };
    if (whole) return full;
    const detail = identity.detail orelse return full;
    var writer: std.Io.Writer = .fixed(buffer);
    writer.writeAll(text[0..detail.start]) catch {};
    writer.writeAll(text[detail.end..identity.end]) catch {};
    const joined = writer.buffered();
    const removed = detail.end - detail.start;
    var shown: Metadata.Identity = .{ .end = joined.len, .role = identity.role };
    if (identity.value) |value| {
        const end = if (value.end >= detail.end) value.end - removed else value.end;
        shown.value = .{ .start = @min(value.start, joined.len), .end = @min(end, joined.len) };
    }
    return .{ .text = joined, .identity = shown };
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

fn metadataCells(sink: *terminal.View.Sink, metadata: *const Metadata, options: *const struct {
    text: []const u8,
    columns: usize,
    role: role.Name,
}) !void {
    const text = options.text;
    const fitted = fitMetadata(text, metadata, options.columns);
    var buffer: [identity_bytes_max]u8 = undefined;
    const identity = shownIdentity(&buffer, text, &metadata.identity, fitted.whole);
    const kept = fitted.kept orelse {
        const shown = identityCut(identity.text, &identity.identity, options.columns);
        return dimCut(sink, &shown, &.{ .role = identity.identity.role, .base = options.role });
    };
    const whole: Cut = .{ .kept = identity.text, .shortened = false };
    try dimCut(sink, &whole, &.{ .role = identity.identity.role, .base = options.role });
    for (metadata.fields[0..kept], 0..) |field, index| {
        const field_text = text[metadata.fieldStart(index)..field.end];
        if (!field.warning) {
            try sink.text(field_text);
            continue;
        }
        std.debug.assert(std.mem.startsWith(u8, field_text, separator));
        try sink.text(separator);
        const warning: Cut = .{ .kept = field_text[separator.len..], .shortened = false };
        try dimCut(sink, &warning, &.{ .role = .warning, .base = options.role });
    }
}

fn dimCut(sink: *terminal.View.Sink, shown: *const Cut, options: *const struct {
    role: ?role.Name,
    base: role.Name,
}) !void {
    const name = options.role orelse {
        try sink.text(shown.kept);
        return shown.writeEllipsis(sink);
    };
    try role.apply(sink, name);
    try attribute.apply(sink, .dim);
    try sink.text(shown.kept);
    try shown.writeEllipsis(sink);
    try attribute.apply(sink, .reset);
    try role.apply(sink, options.base);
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

pub fn notice(placement: *const Placement, style: *const NoticeStyle, text: []const u8) !void {
    const wrapped = switch (style.fit) {
        .wrap => |wrapped| wrapped,
        .head => |*maybe_metadata| return noticeHead(placement, style, &.{
            .text = text,
            .metadata = maybe_metadata,
        }),
    };
    const shown_prefix = terminal.width.truncate(style.prefix, placement.columns);
    var wrap = noticeWrap(style, text, placement.columns);
    var index: usize = 0;
    var start: usize = 0;
    while (wrap.next()) |row| : ({
        index += 1;
        start = text.len - wrap.rest.len;
    }) {
        const line = placement.base + index;
        if (line >= placement.skip +| placement.rows_max) break;
        if (!placement.begin(line)) continue;
        if (index == 0) try noticePrefix(placement.sink, style, shown_prefix);
        if (index > 0 or shown_prefix.len == 0) try role.apply(placement.sink, style.role);
        try noticeBody(placement.sink, style, &.{
            .text = text,
            .row = .{ .start = start, .end = start + row.kept.len },
            .link = wrapped.link,
        });
        try row.writeEllipsis(placement.sink);
        try attribute.apply(placement.sink, .reset);
        placement.end(line);
    }
}

fn noticePrefix(sink: *terminal.View.Sink, style: *const NoticeStyle, prefix: []const u8) !void {
    if (prefix.len == 0) return;
    try role.apply(sink, style.role);
    try sink.text(prefix);
}

fn noticeBody(sink: *terminal.View.Sink, style: *const NoticeStyle, body: *const struct {
    text: []const u8,
    row: Box.Range,
    link: ?Box.Range,
}) !void {
    const text = body.text;
    const row = body.row;
    const link = body.link orelse return sink.text(text[row.start..row.end]);
    const link_start = std.math.clamp(link.start, row.start, row.end);
    const link_end = std.math.clamp(link.end, link_start, row.end);
    try sink.text(text[row.start..link_start]);
    if (link_start < link_end) {
        var look = link_look;
        look.url = text[link.start..link.end];
        try styled(sink, &look, text[link_start..link_end]);
        try role.apply(sink, style.role);
    }
    try sink.text(text[link_end..row.end]);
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

fn noticeHead(placement: *const Placement, style: *const NoticeStyle, options: *const struct {
    text: []const u8,
    metadata: *const ?Metadata,
}) !void {
    if (!placement.begin(placement.base)) return;
    const sink = placement.sink;
    const columns = placement.columns;
    const text = options.text;
    const label = terminal.width.truncate(style.prefix, columns);
    const room = columns -| terminal.width.ofText(label);
    const overflows = if (options.metadata.*) |*metadata|
        fitMetadata(text, metadata, 0).kept == null
    else
        headCut(text, 0).shortened;
    const filled = room == 0 and overflows;
    const shown_label = if (filled) terminal.width.truncate(label, columns -| 1) else label;
    try noticePrefix(sink, style, shown_label);
    if (shown_label.len == 0) try role.apply(sink, style.role);
    if (filled) {
        try sink.text(ellipsis);
    } else if (options.metadata.*) |*metadata| {
        try metadataCells(sink, metadata, &.{ .text = text, .columns = room, .role = style.role });
    } else {
        const shown = headCut(text, room);
        try sink.text(shown.kept);
        try shown.writeEllipsis(sink);
    }
    try attribute.apply(sink, .reset);
    placement.end(placement.base);
}

pub fn box(placement: *const Placement, name: role.Name, body: *const Box) !void {
    var line = placement.base;
    if (body.padded) try boxEdge(placement, &line, name);
    const plain = body.metadata != null;
    const base_role: role.Name = if (plain) .muted else name;
    var lines = BoxLines.init(body);
    while (lines.next()) |source| {
        if (source.offset == 0) {
            if (body.metadata) |*metadata| {
                try metadataRow(placement, &line, metadata, source.text);
                continue;
            }
        }
        var wrap = BoxWrap.init(&source, placement.columns);
        while (wrap.next()) |shown| {
            try boxRow(placement, &line, &.{
                .content = shown.text,
                .marker = shown.marker,
                .role = if (plain or source.lead != null) .muted else base_role,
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
    try sink.text(row.marker);
    const room = placement.columns - terminal.width.ofText(row.marker);
    try sink.text(terminal.width.truncate(row.content, room));
    try sink.spaces(placement.columns -| sink.columns_written);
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
    try metadataCells(sink, metadata, &.{
        .text = text,
        .columns = placement.columns,
        .role = .muted,
    });
    try sink.spaces(placement.columns -| sink.columns_written);
    try attribute.apply(sink, .reset);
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
    var iterator = terminal.width.wrapper(framing.body, placement.columns);
    const window_end = framing.hidden_above +| framing.body_rows;
    var source_offset: usize = 0;
    var source_line: usize = 0;
    var body_count: usize = 0;
    var index: usize = 0;
    while (iterator.nextSpan()) |span| : (index += 1) {
        source_line += std.mem.count(u8, framing.body[source_offset..span.start], "\n");
        source_offset = span.start;
        if (index < framing.hidden_above) continue;
        if (index >= window_end) break;
        const roles = framing.line_roles;
        const maybe_role = if (source_line < roles.len) roles[source_line] else null;
        const content = terminal.width.rowText(framing.body[span.start..span.end]);
        try framedRow(placement, &framing.caret, &line, &.{
            .content = content,
            .offset = span.start,
            .role = maybe_role,
            .marks = framing.marks,
        });
        body_count += 1;
    }
    if (framing.trailing_row and index >= framing.hidden_above and index < window_end) {
        try framedRow(placement, &framing.caret, &line, &.{ .content = "" });
        body_count += 1;
    }
    std.debug.assert(body_count == framing.body_rows);
    if (framing.edges) try frameEdgeRow(placement, &frame, &line, .bottom, framing.hidden_below);
}

fn framedRow(
    placement: *const Placement,
    maybe_caret: *const ?terminal.View.Caret,
    line: *usize,
    row: *const FramedRow,
) !void {
    defer line.* += 1;
    if (!placement.begin(line.*)) return;
    if (row.role) |name| try role.apply(placement.sink, name);
    try markedText(placement.sink, row.content, &.{
        .offset = row.offset,
        .role = row.role,
        .marks = row.marks,
    });
    if (row.role != null) try attribute.apply(placement.sink, .reset);
    if (maybe_caret.*) |caret|
        if (placement.base + caret.row == line.*) placement.sink.setCaret(caret.column);
    placement.end(line.*);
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

pub fn hiddenLabelEnd(options: *const LabelOptions) ?usize {
    var buffer: [32]u8 = undefined;
    const label = moreLabel(&buffer, options) orelse return null;
    return labelColumns(label);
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
    const maybe_segment: ?*const Activity.Segment = if (frame.activity) |*activity|
        switch (activity.motion) {
            .segment => |*segment| segment,
            .chomp => |chomp| return drawChompRange(sink, chomp, options),
        }
    else
        null;
    var column = options.start;
    while (column < options.end) {
        const active = activityAt(maybe_segment, frame, options.edge, column);
        var run_end = column + 1;
        while (run_end < options.end and
            activityAt(maybe_segment, frame, options.edge, run_end) == active) : (run_end += 1)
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

fn drawChompRange(
    sink: *terminal.View.Sink,
    chomp: *const Chomp,
    options: *const FrameRange,
) !void {
    const edge: Chomp.Edge = switch (options.edge) {
        .top => .top,
        .bottom => .bottom,
    };
    var maybe_role: ?role.Name = null;
    for (options.start..options.end) |column| {
        const cell = chomp.cell(edge, column);
        if (maybe_role != cell.role) {
            if (maybe_role != null) try attribute.apply(sink, .reset);
            try role.apply(sink, cell.role);
            maybe_role = cell.role;
        }
        try sink.text(cell.glyph);
    }
}

fn activityAt(
    maybe_segment: ?*const Activity.Segment,
    frame: *const Frame,
    edge: FrameEdge,
    column: usize,
) bool {
    std.debug.assert(column < frame.columns);
    const segment = maybe_segment orelse return false;
    return segmentCovers(segment, &.{
        .columns = frame.columns,
        .edge = edge,
        .column = column,
    });
}

fn segmentCovers(segment: *const Activity.Segment, cell: *const struct {
    columns: usize,
    edge: FrameEdge,
    column: usize,
}) bool {
    return trackCovers(segment, &.{
        .columns = cell.columns,
        .position = switch (cell.edge) {
            .top => cell.column,
            .bottom => switch (segment.style) {
                .orbit => 2 * cell.columns - 1 - cell.column,
                .sweep => cell.columns + cell.column,
            },
        },
    });
}

fn trackCovers(segment: *const Activity.Segment, track: *const struct {
    columns: usize,
    position: usize,
}) bool {
    std.debug.assert(track.columns > 0);
    const track_columns = 2 * track.columns;
    const offset = trackLengthBase(track.columns) - 1;
    const head: usize = @intCast((segment.tick +% offset) % track_columns);
    const distance = if (head >= track.position)
        head - track.position
    else
        track_columns - (track.position - head);
    return distance < trackLength(segment.progress_age_ticks, track.columns);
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

test "the command gutter narrows with the row and keeps one column for text" {
    const identity = "Tool: bash (complete)";
    const command = "ab\ncd";
    const body: Box = .{
        .text = identity ++ "\n" ++ command,
        .metadata = .{ .identity = .{ .end = identity.len, .role = .success } },
        .input = .{ .start = identity.len + 1, .end = identity.len + 1 + command.len },
    };
    const cases = [_]struct { columns: usize, rows: []const []const u8 }{
        .{ .columns = 3, .rows = &.{ "$ a", "↪ b", "  c", "↪ d" } },
        .{ .columns = 2, .rows = &.{ "$a", "↪b", " c", "↪d" } },
        .{ .columns = 1, .rows = &.{ "a", "b", "c", "d" } },
    };
    for (cases) |case| {
        var rig: testing.Rig = undefined;
        rig.init(std.testing.allocator);
        defer rig.deinit();
        const placement = try rig.begin(&.{ .columns = case.columns, .rows = 100 });
        try box(&placement, .text, &body);
        var lines = std.mem.splitSequence(u8, try rig.plain(), "\r\n");
        _ = lines.next().?;
        for (case.rows) |expected| {
            try std.testing.expectEqualStrings(expected, std.mem.trimEnd(u8, lines.next().?, " "));
        }
        try std.testing.expect(lines.next() == null);
        try std.testing.expectEqual(case.rows.len + 1, boxRows(&body, case.columns));
    }
}

test "a command row starts in the gutter, and a detail row starts at the edge" {
    const identity = "Tool: bash (complete)";
    const command = "git diff --check -- paint.zig\n  echo short";
    const body: Box = .{
        .text = identity ++ "\n" ++ command ++ "\nError: Drinky could not run the command.",
        .metadata = .{ .identity = .{ .end = identity.len, .role = .success } },
        .input = .{ .start = identity.len + 1, .end = identity.len + 1 + command.len },
    };
    var rig: testing.Rig = undefined;
    rig.init(std.testing.allocator);
    defer rig.deinit();
    const placement = try rig.begin(&.{ .columns = 20, .rows = 10 });
    try box(&placement, .text, &body);
    var lines = std.mem.splitSequence(u8, try rig.plain(), "\r\n");
    _ = lines.next().?;
    for ([_][]const u8{
        "$ git diff --check",
        "↪ -- paint.zig",
        "    echo short",
        "Error: Drinky could",
        "not run the command.",
    }) |expected| {
        try std.testing.expectEqualStrings(expected, std.mem.trimEnd(u8, lines.next().?, " "));
    }
    try std.testing.expect(lines.next() == null);
    try std.testing.expectEqual(@as(usize, 6), boxRows(&body, 20));
    const muted = comptime role.sequence(.muted);
    try testing.expectShows(try rig.painted(), &.{ muted ++ "$ git", muted ++ "↪ -- paint" });
}

test "a prompt row starts in the gutter without a marker and wraps with the command marker" {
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
    var rig: testing.Rig = undefined;
    rig.init(std.testing.allocator);
    defer rig.deinit();
    const placement = try rig.begin(&.{ .columns = 20, .rows = 10 });
    try box(&placement, .text, &body);
    var lines = std.mem.splitSequence(u8, try rig.plain(), "\r\n");
    _ = lines.next().?;
    for ([_][]const u8{
        "  Review the stop of",
        "↪ the group.",
        "  Change no files.",
    }) |expected| {
        try std.testing.expectEqualStrings(expected, std.mem.trimEnd(u8, lines.next().?, " "));
    }
    try std.testing.expect(lines.next() == null);
    const muted = comptime role.sequence(.muted);
    try testing.expectShows(try rig.painted(), &.{ muted ++ "  Review", muted ++ "↪ the" });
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
        .activity = .{ .motion = .{ .segment = .{ .style = .orbit, .tick = 0 } } },
    });
    defer gpa.free(painted);

    const top = comptime role.sequence(.activity) ++ core.text.repeat("━", 6) ++
        role.sequence(.input_frame) ++ core.text.repeat("─", 14);
    try testing.expectShows(painted, &.{top});
    const unused = comptime role.sequence(.input_frame) ++ role.sequence(.activity);
    try testing.expectHides(painted, &.{unused});
}

test "a chomp frame paints the chomper in its role one line cell behind the hidden label" {
    const gpa = std.testing.allocator;
    var chomp: Chomp = .init(1);
    chomp.fit(&.{
        .columns = 30,
        .bottom_label_end = hiddenLabelEnd(&.{ .edge = .bottom, .more = 5, .columns = 30 }),
    });
    for (0..2) |_| chomp.advance();
    const painted = try paintedFramed(gpa, 30, &.{
        .body = core.text.repeat("a\n", 5) ++ "x",
        .body_rows = 1,
        .hidden_below = 5,
        .activity = .{ .motion = .{ .chomp = &chomp } },
    });
    defer gpa.free(painted);

    const start = comptime role.sequence(.muted) ++ " ↓5 \x1b[0m" ++ role.sequence(.input_frame) ++
        "─\x1b[0m" ++ role.sequence(.chomper) ++ "ᗧ";
    try testing.expectShows(painted, &.{start});
}

test "a frame edge label resets faint before a segment that follows it" {
    const gpa = std.testing.allocator;
    const painted = try paintedFramed(gpa, 20, &.{
        .body = core.text.repeat("a\n", 3) ++ "x",
        .body_rows = 1,
        .hidden_above = 3,
        .activity = .{ .motion = .{ .segment = .{ .style = .orbit, .tick = 7 } } },
    });
    defer gpa.free(painted);

    const segment = comptime role.sequence(.muted) ++ " ↑3 \x1b[0m" ++
        role.sequence(.activity) ++ core.text.repeat("━", 6);
    try testing.expectShows(painted, &.{segment});
}

test "each style moves a segment one column per tick along its path over both frame edges" {
    const cases = [_]struct {
        style: Activity.Segment.Style,
        tick: u64,
        columns: usize,
        edges: [2][]const u8,
    }{
        .{ .style = .orbit, .tick = 0, .columns = 10, .edges = .{ "######----", "----------" } },
        .{ .style = .orbit, .tick = 7, .columns = 10, .edges = .{ "-------###", "-------###" } },
        .{ .style = .orbit, .tick = 17, .columns = 10, .edges = .{ "###-------", "###-------" } },
        .{ .style = .sweep, .tick = 7, .columns = 10, .edges = .{ "-------###", "###-------" } },
        .{ .style = .sweep, .tick = 17, .columns = 10, .edges = .{ "###-------", "-------###" } },
        .{ .style = .orbit, .tick = 0, .columns = 1, .edges = .{ "#", "-" } },
        .{ .style = .orbit, .tick = 1, .columns = 1, .edges = .{ "-", "#" } },
    };
    for (cases) |case| {
        const segment: Activity.Segment = .{ .style = case.style, .tick = case.tick };
        try expectCovered(&segment, case.columns, &case.edges);
    }
}

fn expectCovered(
    segment: *const Activity.Segment,
    columns: usize,
    edges: *const [2][]const u8,
) !void {
    for ([_]FrameEdge{ .top, .bottom }, edges) |edge, expected| {
        var shown: [10]u8 = undefined;
        for (shown[0..columns], 0..) |*slot, column| {
            const covered = segmentCovers(segment, &.{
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
        style: Activity.Segment.Style,
        tick: u64,
        age_ticks: ?u64,
        columns: usize,
        edges: [2][]const u8,
    }{
        .{ .style = .orbit, .tick = 0, .age_ticks = null, .columns = 10, .edges = .{
            "######----",
            "----------",
        } },
        .{ .style = .orbit, .tick = 0, .age_ticks = 30, .columns = 10, .edges = .{
            "######----",
            "----------",
        } },
        .{ .style = .orbit, .tick = 0, .age_ticks = 31, .columns = 10, .edges = .{
            "######----",
            "#---------",
        } },
        .{ .style = .orbit, .tick = 0, .age_ticks = 36, .columns = 10, .edges = .{
            "######----",
            "#---------",
        } },
        .{ .style = .orbit, .tick = 0, .age_ticks = 37, .columns = 10, .edges = .{
            "######----",
            "##--------",
        } },
        .{ .style = .orbit, .tick = 7, .age_ticks = 37, .columns = 10, .edges = .{
            "-----#####",
            "-------###",
        } },
        .{ .style = .orbit, .tick = 0, .age_ticks = 1000, .columns = 10, .edges = .{
            "######----",
            "####------",
        } },
        .{ .style = .sweep, .tick = 0, .age_ticks = 37, .columns = 10, .edges = .{
            "######----",
            "--------##",
        } },
        .{ .style = .orbit, .tick = 0, .age_ticks = 1000, .columns = 4, .edges = .{
            "####",
            "----",
        } },
    };
    for (cases) |case| {
        try expectCovered(&.{
            .style = case.style,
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
        .marks = &.{.{ .start = 2, .end = 2 + marker.len, .role = .accent }},
    });
    defer gpa.free(painted);
    const row = comptime "\r\nab" ++ role.sequence(.accent) ++ marker ++ "\x1b[0mcd\r\n";
    try testing.expectShows(painted, &.{row});
}

test "a mark that wraps keeps its role on every row it crosses" {
    const gpa = std.testing.allocator;
    const marker = "\u{200B}[Paste #1: 11 lines]\u{200B}";
    const painted = try paintedFramed(gpa, 12, &.{
        .body = marker,
        .body_rows = 2,
        .marks = &.{.{ .start = 0, .end = marker.len, .role = .accent }},
    });
    defer gpa.free(painted);
    const opened = comptime "\r\n" ++ role.sequence(.accent) ++ "\u{200B}[Paste #1:\x1b[0m\r\n";
    const carried = comptime "\r\n" ++ role.sequence(.accent) ++ "11 lines]\u{200B}\x1b[0m\r\n";
    try testing.expectShows(painted, &.{opened});
    try testing.expectShows(painted, &.{carried});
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
        .line_roles = &roles,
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

test "a notice keeps its text where the prefix fills the row" {
    const gpa = std.testing.allocator;
    const style: NoticeStyle = .{ .role = .@"error", .prefix = "Error: " };
    const plain = try paintedNotice(gpa, &style, "boom", 7);
    defer gpa.free(plain);
    try std.testing.expectEqualStrings("Error: \r\nboom", plain);
    try std.testing.expectEqual(@as(usize, 2), noticeRows(&style, "boom", 7));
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

test "a notice breaks its rows at a separator" {
    const gpa = std.testing.allocator;
    const parts = [_][]const u8{
        "Enter: Send",
        "Shift+Enter: New line",
        "Esc: Cancel",
        "/help: Commands",
    };
    const text = parts[0] ++ separator ++ parts[1] ++ separator ++ parts[2] ++
        separator ++ parts[3];
    const style: NoticeStyle = .{ .role = .muted };
    for ([_]usize{ 98, 60, 40, 22, 12 }) |columns| {
        const plain = try paintedNotice(gpa, &style, text, columns);
        defer gpa.free(plain);
        var rows = std.mem.splitSequence(u8, plain, "\r\n");
        var count: usize = 0;
        while (rows.next()) |row| : (count += 1) {
            try std.testing.expect(terminal.width.ofText(row) <= columns);
            try std.testing.expect(!std.mem.startsWith(u8, row, "\u{00B7}"));
            try std.testing.expect(!std.mem.endsWith(u8, row, "\u{00B7}"));
        }
        try std.testing.expectEqual(noticeRows(&style, text, columns), count);
        if (columns < 21) continue;
        for (parts) |part| try testing.expectShows(plain, &.{part});
    }
    const plain = try paintedNotice(gpa, &style, text, 40);
    defer gpa.free(plain);
    try std.testing.expect(std.mem.find(
        u8,
        plain,
        "Enter: Send \u{00B7} Shift+Enter: New line\r\n",
    ) != null);

    const narrow = try paintedNotice(gpa, &style, text, 12);
    defer gpa.free(narrow);
    var narrow_rows = std.mem.splitSequence(u8, narrow, "\r\n");
    try std.testing.expectEqualStrings("Enter: Send", narrow_rows.next().?);
    try std.testing.expectEqualStrings("Shift+Enter" ++ ellipsis, narrow_rows.next().?);
    try std.testing.expectEqualStrings("Esc: Cancel", narrow_rows.next().?);
    try std.testing.expectEqualStrings("/help: Comm" ++ ellipsis, narrow_rows.next().?);
    try std.testing.expect(narrow_rows.next() == null);
}

test "a notice sentence breaks between its words and keeps its tail" {
    const gpa = std.testing.allocator;
    const style: NoticeStyle = .{ .role = .muted };
    const text = "Drinky could not open the file because of error AccessDenied.";
    const plain = try paintedNotice(gpa, &style, text, 20);
    defer gpa.free(plain);

    var rows = std.mem.splitSequence(u8, plain, "\r\n");
    while (rows.next()) |row| {
        try std.testing.expect(terminal.width.ofText(row) <= 20);
        try std.testing.expect(!std.mem.endsWith(u8, row, " "));
    }
    try testing.expectShows(plain, &.{"Drinky could not"});
    try testing.expectShows(plain, &.{"AccessDenied."});
    try testing.expectHides(plain, &.{ellipsis});
    const word = try paintedNotice(gpa, &style, "AccessDeniedError", 8);
    defer gpa.free(word);
    try std.testing.expectEqualStrings("AccessDe\r\nniedErro\r\nr", word);
}

test "a notice prefix opens its first row alone" {
    const gpa = std.testing.allocator;
    const style: NoticeStyle = .{ .role = .@"error", .prefix = "Error: " };
    const text = "Drinky could not read the file.\nTry again.";
    const plain = try paintedNotice(gpa, &style, text, 24);
    defer gpa.free(plain);

    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, plain, "Error: "));
    try std.testing.expect(std.mem.startsWith(u8, plain, "Error: Drinky could"));
    var rows = std.mem.splitSequence(u8, plain, "\r\n");
    var count: usize = 0;
    while (rows.next()) |row| : (count += 1) {
        try std.testing.expect(terminal.width.ofText(row) <= 24);
        if (count > 0) try std.testing.expect(!std.mem.startsWith(u8, row, " "));
    }
    try std.testing.expectEqual(noticeRows(&style, text, 24), count);
    try testing.expectShows(plain, &.{"Try again."});
}

test "a head notice keeps one row and marks its cut" {
    const gpa = std.testing.allocator;
    const style: NoticeStyle = .{ .role = .muted, .fit = .{ .head = null } };
    const text = "Drinky sends no message until the canceled turn ends.\nnot another row";
    try std.testing.expectEqual(@as(usize, 1), noticeRows(&style, text, 16));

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

    const tagged: NoticeStyle = .{
        .role = .@"error",
        .prefix = "Error: ",
        .fit = .{ .head = null },
    };
    const filled = try paintedNotice(gpa, &tagged, "boom", 7);
    defer gpa.free(filled);
    try std.testing.expectEqualStrings("Error:" ++ ellipsis, filled);
    const fits = try paintedNotice(gpa, &tagged, "boom", 11);
    defer gpa.free(fits);
    try std.testing.expectEqualStrings("Error: boom", fits);
}

test "a notice prefix row stands for an empty first line" {
    const gpa = std.testing.allocator;
    const style: NoticeStyle = .{ .role = .@"error", .prefix = "Error: " };
    const plain = try paintedNotice(gpa, &style, "\nTry again.", 7);
    defer gpa.free(plain);
    try std.testing.expectEqualStrings("Error: \r\nTry\r\nagain.", plain);
    try std.testing.expectEqual(@as(usize, 3), noticeRows(&style, "\nTry again.", 7));
}

test "a wide notice prefix fits in a one-column row" {
    const gpa = std.testing.allocator;
    var rig: testing.Rig = undefined;
    rig.init(gpa);
    defer rig.deinit();

    const style: NoticeStyle = .{ .role = .muted, .prefix = "你" };
    try std.testing.expectEqual(@as(usize, 3), noticeRows(&style, "hi", 1));
    try std.testing.expectEqual(@as(usize, 1), noticeRows(&style, "", 1));

    const placement = try rig.begin(&.{ .columns = 1, .rows = 8 });
    try notice(&placement, &style, "hi");

    const plain = try rig.plain();
    var rows = std.mem.splitSequence(u8, plain, "\r\n");
    try std.testing.expectEqualStrings("\u{FFFD}", rows.next().?);
    try std.testing.expectEqualStrings("h", rows.next().?);
    try std.testing.expectEqualStrings("i", rows.next().?);
    try std.testing.expect(rows.next() == null);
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
