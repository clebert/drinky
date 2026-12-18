const std = @import("std");
const application = @import("application");

const core = @import("core");
const terminal = @import("terminal");

const paint = @import("paint.zig");
const role = @import("role.zig");
const testing = @import("testing.zig");

const Editor = @This();

gpa: std.mem.Allocator,
draft: Draft,
caret: usize,
window: paint.Window,
goal_column: ?usize,
paste_id_next: u64,
capture: std.ArrayList(u8),

const Expansion = enum { draft, submission };

const Draft = struct {
    visible: std.ArrayList(u8),
    atoms: std.ArrayList(Atom),

    const empty: Draft = .{ .visible = .empty, .atoms = .empty };

    const Atom = struct {
        start: usize,
        end: usize,
        payload: []u8,
        payload_hash: u64,
    };

    fn deinit(self: *Draft, gpa: std.mem.Allocator) void {
        for (self.atoms.items) |atom| gpa.free(atom.payload);
        self.atoms.deinit(gpa);
        self.visible.deinit(gpa);
    }

    fn clear(self: *Draft, gpa: std.mem.Allocator) void {
        for (self.atoms.items) |atom| gpa.free(atom.payload);
        self.atoms.clearRetainingCapacity();
        self.visible.clearRetainingCapacity();
    }

    fn expanded(self: *const Draft, gpa: std.mem.Allocator, purpose: Expansion) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        try out.ensureTotalCapacityPrecise(gpa, try self.expandedLen());
        var position: usize = 0;
        for (self.atoms.items) |atom| {
            out.appendSliceAssumeCapacity(self.visible.items[position..atom.start]);
            out.appendSliceAssumeCapacity(atom.payload);
            position = atom.end;
        }
        out.appendSliceAssumeCapacity(self.visible.items[position..]);
        if (purpose == .submission) {
            const trimmed = std.mem.trim(u8, out.items, application.reference.blank_bytes);
            std.mem.copyForwards(u8, out.items, trimmed);
            out.items.len = trimmed.len;
        }
        return out.toOwnedSlice(gpa);
    }

    fn blank(self: *const Draft) bool {
        var position: usize = 0;
        for (self.atoms.items) |atom| {
            if (!paint.isBlank(self.visible.items[position..atom.start])) return false;
            if (!paint.isBlank(atom.payload)) return false;
            position = atom.end;
        }
        return paint.isBlank(self.visible.items[position..]);
    }

    fn expandedLen(self: *const Draft) !usize {
        var total: usize = self.visible.items.len;
        for (self.atoms.items) |atom| {
            total = try std.math.sub(usize, total, atom.end - atom.start);
            total = try std.math.add(usize, total, atom.payload.len);
        }
        return total;
    }
};

const Splice = struct {
    from: usize,
    to: usize,
    bytes: []const u8 = "",
    new_atoms: []const Draft.Atom = &.{},
};

const line_breaks: terminal.width.NativeRows.LineBreaks = .unicode;
const line_count_max = 10;
const byte_count_max = 1000;
const marker_role: role.Name = .accent;
const digits_max = std.math.log10_int(@as(u64, std.math.maxInt(u64))) + 1;
const label_len_max = 2 * terminal.width.grapheme_boundary.len + "[Paste #".len + digits_max +
    ": ".len + digits_max + " lines]".len;

const Target = struct { row: usize, goal: union(enum) { caret, column: usize } };

pub fn init(gpa: std.mem.Allocator) Editor {
    return .{
        .gpa = gpa,
        .draft = .empty,
        .caret = 0,
        .window = .{},
        .goal_column = null,
        .paste_id_next = 1,
        .capture = .empty,
    };
}

pub fn deinit(self: *Editor) void {
    self.draft.deinit(self.gpa);
    self.capture.deinit(self.gpa);
}

pub fn visible(self: *const Editor) []const u8 {
    return self.draft.visible.items;
}

pub fn draftHash(self: *const Editor) u64 {
    var hasher: std.hash.Wyhash = .init(self.draft.atoms.items.len);
    for (self.draft.atoms.items) |atom| {
        std.hash.autoHash(&hasher, atom.start);
        std.hash.autoHash(&hasher, atom.end);
        std.hash.autoHash(&hasher, atom.payload_hash);
    }
    hasher.update(self.visible());
    return hasher.final();
}

pub fn expanded(self: *const Editor, purpose: Expansion) ![]u8 {
    return self.draft.expanded(self.gpa, purpose);
}

pub fn blank(self: *const Editor) bool {
    return self.draft.blank();
}

pub fn clear(self: *Editor) void {
    self.draft.clear(self.gpa);
    self.capture.clearRetainingCapacity();
    self.caret = 0;
    self.window = .{};
    self.goal_column = null;
}

pub fn paste(self: *Editor, bytes: []const u8, final: bool) !void {
    errdefer self.capture.clearRetainingCapacity();
    try self.capture.appendSlice(self.gpa, bytes);
    if (!final) return;
    try self.finalizePaste();
    self.capture.clearRetainingCapacity();
}

fn finalizePaste(self: *Editor) !void {
    const bytes = self.capture.items;
    if (bytes.len == 0) return;
    const line_count = 1 + line_breaks.count(bytes);
    if (line_count <= line_count_max and bytes.len <= byte_count_max) {
        try self.splice(&.{ .from = self.caret, .to = self.caret, .bytes = bytes });
        return;
    }
    if (self.paste_id_next == std.math.maxInt(u64)) return error.PasteIdExhausted;
    const id = self.paste_id_next;
    var buffer: [label_len_max]u8 = undefined;
    const span = markerSpan(&buffer, &.{
        .id = id,
        .line_count = line_count,
        .byte_count = bytes.len,
    });
    try self.draft.visible.ensureUnusedCapacity(self.gpa, span.len);
    try self.draft.atoms.ensureUnusedCapacity(self.gpa, 1);
    const payload = try self.capture.toOwnedSlice(self.gpa);
    errdefer self.gpa.free(payload);
    try self.splice(&.{
        .from = self.caret,
        .to = self.caret,
        .bytes = span,
        .new_atoms = &.{.{
            .start = 0,
            .end = span.len,
            .payload = payload,
            .payload_hash = std.hash.Wyhash.hash(0, payload),
        }},
    });
    self.paste_id_next += 1;
}

fn markerSpan(
    buffer: []u8,
    marker: *const struct { id: u64, line_count: usize, byte_count: usize },
) []const u8 {
    if (marker.line_count > line_count_max) {
        const form = terminal.width.grapheme_boundary ++ "[Paste #{d}: {d} lines]" ++
            terminal.width.grapheme_boundary;
        return std.mem.print(buffer, form, .{ marker.id, marker.line_count }) catch unreachable;
    }
    const form = terminal.width.grapheme_boundary ++ "[Paste #{d}: {d} bytes]" ++
        terminal.width.grapheme_boundary;
    return std.mem.print(buffer, form, .{ marker.id, marker.byte_count }) catch unreachable;
}

pub fn insertCodepoint(self: *Editor, codepoint: u21) !void {
    var buffer: [4]u8 = undefined;
    const length = std.unicode.utf8Encode(codepoint, &buffer) catch unreachable;
    try self.insert(buffer[0..length]);
}

pub fn insert(self: *Editor, bytes: []const u8) !void {
    try self.splice(&.{ .from = self.caret, .to = self.caret, .bytes = bytes });
}

pub fn prependText(self: *Editor, text: []const u8) !void {
    if (text.len == 0) return;
    if (self.capture.items.len == 0 and self.blank()) {
        self.clear();
        return self.insert(text);
    }
    const extra = try std.math.add(usize, text.len, "\n".len);
    try self.draft.visible.ensureUnusedCapacity(self.gpa, extra);
    self.splice(&.{ .from = 0, .to = 0, .bytes = "\n" }) catch unreachable;
    self.splice(&.{ .from = 0, .to = 0, .bytes = text }) catch unreachable;
}

fn splice(self: *Editor, edit: *const Splice) !void {
    const visible_list = &self.draft.visible;
    const atoms = &self.draft.atoms;
    std.debug.assert(edit.from <= edit.to);
    std.debug.assert(edit.to <= visible_list.items.len);

    var remove_from: usize = atoms.items.len;
    var remove_to: usize = atoms.items.len;
    for (atoms.items, 0..) |atom, index| {
        if (edit.to <= atom.start or edit.from >= atom.end) continue;
        if (edit.from > atom.start or atom.end > edit.to) return error.PasteAtomSplit;
        remove_from = @min(remove_from, index);
        remove_to = index + 1;
    }

    const removed = edit.to - edit.from;
    const shifted_len = try std.math.add(usize, visible_list.items.len - removed, edit.bytes.len);
    try visible_list.ensureTotalCapacity(self.gpa, shifted_len);
    try atoms.ensureUnusedCapacity(self.gpa, edit.new_atoms.len);

    for (atoms.items[remove_from..remove_to]) |atom| self.gpa.free(atom.payload);
    atoms.replaceRangeAssumeCapacity(remove_from, remove_to - remove_from, &.{});
    visible_list.replaceRangeAssumeCapacity(edit.from, edit.to - edit.from, edit.bytes);
    for (atoms.items) |*atom| {
        if (atom.start >= edit.to) {
            atom.start = atom.start - removed + edit.bytes.len;
            atom.end = atom.end - removed + edit.bytes.len;
        }
    }
    var insert_index = atomIndexAfter(atoms.items, edit.from);
    for (edit.new_atoms) |atom| {
        var shifted = atom;
        shifted.start += edit.from;
        shifted.end += edit.from;
        atoms.insertAssumeCapacity(insert_index, shifted);
        insert_index += 1;
    }
    self.goal_column = null;
    if (self.caret >= edit.to) {
        self.caret = self.caret - removed + edit.bytes.len;
    } else if (self.caret > edit.from) {
        self.caret = edit.from + edit.bytes.len;
    }
    self.caret = terminal.width.boundaryAtOrAfter(visible_list.items, self.caret);
}

fn atomStartingAt(self: *const Editor, offset: usize) ?Draft.Atom {
    for (self.draft.atoms.items) |atom| if (atom.start == offset) return atom;
    return null;
}

fn atomEndingAt(self: *const Editor, offset: usize) ?Draft.Atom {
    for (self.draft.atoms.items) |atom| if (atom.end == offset) return atom;
    return null;
}

fn atomIndexAfter(atoms: []const Draft.Atom, offset: usize) usize {
    var index: usize = 0;
    while (index < atoms.len and atoms[index].end <= offset) index += 1;
    return index;
}

pub fn backspace(self: *Editor) void {
    if (self.caret == 0) return;
    if (self.atomEndingAt(self.caret)) |atom| {
        self.splice(&.{ .from = atom.start, .to = atom.end }) catch unreachable;
        return;
    }
    const previous = terminal.width.boundaryBefore(self.draft.visible.items, self.caret);
    self.splice(&.{ .from = previous, .to = self.caret }) catch unreachable;
}

pub fn moveLeft(self: *Editor) void {
    self.goal_column = null;
    if (self.caret == 0) return;
    if (self.atomEndingAt(self.caret)) |atom| {
        self.caret = atom.start;
        return;
    }
    self.caret = terminal.width.boundaryBefore(self.draft.visible.items, self.caret);
}

pub fn moveRight(self: *Editor) void {
    self.goal_column = null;
    if (self.caret >= self.draft.visible.items.len) return;
    if (self.atomStartingAt(self.caret)) |atom| {
        self.caret = atom.end;
        return;
    }
    self.caret = terminal.width.boundaryAfter(self.draft.visible.items, self.caret);
}

pub fn moveHome(self: *Editor) void {
    self.goal_column = null;
    self.caret = 0;
}

pub fn moveEnd(self: *Editor) void {
    self.goal_column = null;
    self.caret = self.draft.visible.items.len;
}

fn layout(self: *const Editor, columns: usize) terminal.width.NativeRows {
    var lines = terminal.width.NativeRows.init(self.visible(), columns);
    lines.breaks = line_breaks;
    return lines;
}

pub fn moveUp(self: *Editor, columns: usize) void {
    const row = self.layout(columns).measure(self.caret).caret.row;
    if (row == 0) {
        self.moveHome();
        return;
    }
    const goal = self.goal_column orelse
        self.logical(columns, &.{ .row = row, .goal = .caret }).column;
    self.goal_column = goal;
    self.caret = self.logical(columns, &.{ .row = row - 1, .goal = .{ .column = goal } }).offset;
    std.debug.assert(self.legalCaret(self.caret));
}

pub fn moveDown(self: *Editor, columns: usize) void {
    const measured = self.layout(columns).measure(self.caret);
    const row = measured.caret.row;
    if (row + 1 >= measured.rows) {
        self.moveEnd();
        return;
    }
    const goal = self.goal_column orelse
        self.logical(columns, &.{ .row = row, .goal = .caret }).column;
    self.goal_column = goal;
    self.caret = self.logical(columns, &.{ .row = row + 1, .goal = .{ .column = goal } }).offset;
    std.debug.assert(self.legalCaret(self.caret));
}

fn logical(
    self: *const Editor,
    columns: usize,
    target: *const Target,
) terminal.width.NativeRows.Position {
    var lines = self.layout(columns);
    var current: usize = 0;
    const row = while (lines.next()) |row| : (current += 1) {
        if (current == target.row) break row;
    } else return .{ .offset = lines.text.len, .column = 0 };
    var physical: terminal.width.NativeRows.Position = .{ .offset = row.start, .column = 0 };
    var offset = self.rowStart(&row);
    var column: usize = 0;
    while (offset < row.caret_end) {
        switch (target.goal) {
            .caret => if (offset >= self.caret) break,
            .column => |goal| if (column >= goal) break,
        }
        if (self.atomStartingAt(offset)) |atom| {
            if (atom.end > row.caret_end) break;
            column += 1;
            offset = atom.end;
            continue;
        }
        while (physical.offset < offset) physical = lines.advance(physical);
        const after = lines.advance(physical);
        const width = after.column - physical.column;
        if (target.goal == .column and column + width > target.goal.column) break;
        physical = after;
        column += width;
        offset = after.offset;
    }
    return .{ .offset = offset, .column = column };
}

fn rowStart(self: *const Editor, row: *const terminal.width.NativeRows.Row) usize {
    for (self.draft.atoms.items) |atom| {
        if (row.start <= atom.start or row.start >= atom.end) continue;
        if (row.start == atom.start + terminal.width.grapheme_boundary.len) return atom.start;
        if (atom.end > row.caret_end and self.caret >= atom.end) return atom.start;
        return atom.end;
    }
    return row.start;
}

fn legalCaret(self: *const Editor, offset: usize) bool {
    const text = self.draft.visible.items;
    if (terminal.width.boundaryAtOrAfter(text, offset) != offset) return false;
    for (self.draft.atoms.items) |atom| {
        if (atom.start < offset and offset < atom.end) return false;
    }
    return true;
}

pub fn reflow(self: *Editor, size: terminal.View.Size, rows_max: usize) void {
    const measured = self.layout(size.columns).measure(self.caret);
    self.window.follow(&extent(&measured, size, rows_max), measured.caret.row);
}

pub fn rows(self: *const Editor, size: terminal.View.Size, rows_max: usize) usize {
    const measured = self.layout(size.columns).measure(self.caret);
    return extent(&measured, size, rows_max).rows();
}

fn extent(
    measured: *const terminal.width.NativeRows.Measurement,
    size: terminal.View.Size,
    rows_max: usize,
) paint.Window.Extent {
    return .{
        .body_rows = @max(measured.rows, measured.caret.row + 1),
        .viewport_rows = size.rows,
        .rows_max = rows_max,
    };
}

pub fn render(
    self: *const Editor,
    placement: *const paint.Placement,
    options: *const paint.RenderOptions,
    rows_max: usize,
) !void {
    const lines = self.layout(placement.columns);
    const measured = lines.measure(self.caret);
    const body = extent(&measured, .{
        .columns = placement.columns,
        .rows = options.viewport_rows,
    }, rows_max);
    const shown = self.window.shown(&body);
    const atoms = self.draft.atoms.items;
    const marks = try self.gpa.alloc(paint.Mark, atoms.len);
    defer self.gpa.free(marks);
    for (marks, atoms) |*mark, atom|
        mark.* = .{ .start = atom.start, .end = atom.end, .role = marker_role };
    try paint.framed(placement, &.{
        .body = lines.text,
        .body_rows = shown.body_rows,
        .edges = shown.edges,
        .layout = .{ .draft = .{
            .breaks = lines.breaks,
            .measured = measured,
        } },
        .hidden_above = shown.hidden_above,
        .hidden_below = shown.hidden_below,
        .marks = marks,
        .activity = options.activity,
    });
}

test "caret movement and backspace" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    try editor.insert("abc");
    editor.moveLeft();
    try editor.insertCodepoint('X');
    try std.testing.expectEqualStrings("abXc", editor.visible());
    editor.backspace();
    try std.testing.expectEqualStrings("abc", editor.visible());
    editor.moveHome();
    try std.testing.expectEqual(@as(usize, 0), editor.caret);
    editor.moveEnd();
    try std.testing.expectEqual(@as(usize, 3), editor.caret);
}

fn moveCaretTo(editor: *Editor, offset: usize) !void {
    for (0..editor.visible().len) |_| editor.moveLeft();
    for (0..editor.visible().len) |_| {
        if (editor.caret == offset) return;
        editor.moveRight();
    }
    if (editor.caret != offset) return error.TestCaretUnreachable;
}

test "malformed bytes and controls move by displayed units" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    try editor.insert("\xf0\x9f");
    editor.moveLeft();
    try std.testing.expectEqual(@as(usize, 1), editor.caret);
    editor.moveEnd();
    editor.backspace();
    try std.testing.expectEqualStrings("\xf0", editor.visible());

    editor.clear();
    try editor.insert("e\r\u{0301}");
    editor.moveLeft();
    editor.backspace();
    try std.testing.expectEqualStrings("e\u{0301}", editor.visible());
    try std.testing.expectEqual(editor.visible().len, editor.caret);

    editor.clear();
    try editor.insert("\xc3\xff\xa9");
    editor.moveLeft();
    editor.backspace();
    try std.testing.expectEqualStrings("é", editor.visible());
    try std.testing.expectEqual(editor.visible().len, editor.caret);
}

test "a pasted CRLF is one editing unit and keeps both bytes until deletion" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    try pasteWhole(&editor, "a\r\nb");
    editor.moveLeft();
    editor.backspace();
    try expectExpanded(&editor, "ab");
    try editor.insert("\r\n");
    editor.moveLeft();
    try std.testing.expectEqual(1, editor.caret);
    editor.moveRight();
    try std.testing.expectEqual(3, editor.caret);
    try expectExpanded(&editor, "a\r\nb");
}

test "backspace deletes a whole grapheme cluster" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    try editor.insert("👍\u{1F3FD}");
    editor.backspace();
    try std.testing.expectEqualStrings("", editor.visible());
    try editor.insert("e\u{0301}");
    editor.backspace();
    try std.testing.expectEqualStrings("", editor.visible());
    try editor.insert("🇯🇵");
    editor.backspace();
    try std.testing.expectEqualStrings("", editor.visible());
    try editor.insert("👨\u{200D}👩\u{200D}👧\u{200D}👦");
    editor.backspace();
    try std.testing.expectEqualStrings("", editor.visible());
}

test "backspace peels one cluster at a time and leaves neighbours intact" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    try editor.insert("a👍\u{1F3FD}b");
    editor.backspace();
    try std.testing.expectEqualStrings("a👍\u{1F3FD}", editor.visible());
    editor.backspace();
    try std.testing.expectEqualStrings("a", editor.visible());
    editor.backspace();
    try std.testing.expectEqualStrings("", editor.visible());
}

test "insert keeps the caret on a cluster boundary when text fuses" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    try editor.insert("\u{0301}");
    editor.moveHome();
    try editor.insert("e");
    try std.testing.expectEqualStrings("e\u{0301}", editor.visible());
    try std.testing.expectEqual(@as(usize, 3), editor.caret);
    editor.backspace();
    try std.testing.expectEqualStrings("", editor.visible());
    try editor.insert("🇵");
    editor.moveHome();
    try editor.insert("🇯");
    try std.testing.expectEqualStrings("🇯🇵", editor.visible());
    try std.testing.expectEqual(@as(usize, 8), editor.caret);
}

test "left and right move by whole grapheme cluster" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    try editor.insert("a👍\u{1F3FD}b");
    try std.testing.expectEqual(@as(usize, 10), editor.caret);
    editor.moveLeft();
    try std.testing.expectEqual(@as(usize, 9), editor.caret);
    editor.moveLeft();
    try std.testing.expectEqual(@as(usize, 1), editor.caret);
    editor.moveLeft();
    try std.testing.expectEqual(@as(usize, 0), editor.caret);
    editor.moveRight();
    try std.testing.expectEqual(@as(usize, 1), editor.caret);
    editor.moveRight();
    try std.testing.expectEqual(@as(usize, 9), editor.caret);
    editor.moveRight();
    try std.testing.expectEqual(@as(usize, 10), editor.caret);
}

fn pasteWhole(editor: *Editor, payload: []const u8) !void {
    try editor.paste(payload, true);
}

fn expectExpanded(editor: *const Editor, expected: []const u8) !void {
    const text = try editor.expanded(.submission);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(expected, text);
}

const eleven_lines = "a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk";
const ten_lines = "a\nb\nc\nd\ne\nf\ng\nh\ni\nj";

test "the line threshold collapses more than ten logical lines" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    try pasteWhole(&editor, ten_lines);
    try std.testing.expectEqual(@as(usize, 0), editor.draft.atoms.items.len);
    try std.testing.expectEqualStrings(ten_lines, editor.visible());

    editor.clear();
    try pasteWhole(&editor, eleven_lines);
    try std.testing.expectEqual(@as(usize, 1), editor.draft.atoms.items.len);
    try std.testing.expectEqualStrings("\u{200B}[Paste #1: 11 lines]\u{200B}", editor.visible());
    try expectExpanded(&editor, eleven_lines);

    editor.clear();
    try pasteWhole(&editor, "a\nb\nc\nd\ne\nf\ng\nh\ni\nj\n");
    try std.testing.expectEqual(@as(usize, 1), editor.draft.atoms.items.len);
    try std.testing.expectEqualStrings("\u{200B}[Paste #2: 11 lines]\u{200B}", editor.visible());

    editor.clear();
    const separated = ten_lines ++ "\u{2028}\u{2029}k";
    try pasteWhole(&editor, separated);
    try std.testing.expectEqualStrings("\u{200B}[Paste #3: 12 lines]\u{200B}", editor.visible());
    try expectExpanded(&editor, separated);
}

test "the byte threshold collapses more than a thousand bytes" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    const long = core.text.repeat("x", 1000);
    try pasteWhole(&editor, long);
    try std.testing.expectEqual(@as(usize, 0), editor.draft.atoms.items.len);
    try std.testing.expectEqualStrings(long, editor.visible());

    editor.clear();
    const longer = core.text.repeat("x", 1001);
    try pasteWhole(&editor, longer);
    try std.testing.expectEqualStrings("\u{200B}[Paste #1: 1001 bytes]\u{200B}", editor.visible());
    try expectExpanded(&editor, longer);
}

test "the byte threshold counts bytes, not characters" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    const multibyte = core.text.repeat("é", 501);
    try pasteWhole(&editor, multibyte);
    try std.testing.expectEqualStrings("\u{200B}[Paste #1: 1002 bytes]\u{200B}", editor.visible());
    try expectExpanded(&editor, multibyte);

    editor.clear();
    const malformed = core.text.repeat("\xff", 1001);
    try pasteWhole(&editor, malformed);
    try std.testing.expectEqualStrings("\u{200B}[Paste #2: 1001 bytes]\u{200B}", editor.visible());
    try expectExpanded(&editor, malformed);
}

test "a lone CR is payload, and CRLF counts one line" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    try pasteWhole(&editor, core.text.repeat("x\r", 11));
    try std.testing.expectEqual(@as(usize, 0), editor.draft.atoms.items.len);

    editor.clear();
    const crlf = core.text.repeat("x\r\n", 11);
    try pasteWhole(&editor, crlf);
    try std.testing.expectEqualStrings("\u{200B}[Paste #1: 12 lines]\u{200B}", editor.visible());
    try editor.insert(">");
    try expectExpanded(&editor, crlf ++ ">");
}

test "the line form wins when both thresholds are crossed" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    const line = core.text.repeat("x", 100);
    const big = core.text.repeat(line ++ "\n", 10) ++ line;
    try pasteWhole(&editor, big);
    try std.testing.expectEqualStrings("\u{200B}[Paste #1: 11 lines]\u{200B}", editor.visible());
    try expectExpanded(&editor, big);
}

test "an empty paste is a no-op" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    try pasteWhole(&editor, "");
    try std.testing.expectEqualStrings("", editor.visible());
    try std.testing.expectEqual(@as(u64, 1), editor.paste_id_next);
}

test "a paste split across chunks collapses to one atom" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    try editor.paste("a\nb\nc\n", false);
    try editor.paste("d\ne\nf\n", false);
    try editor.paste("g\nh\ni\n", false);
    try editor.paste("j\nk", true);
    try std.testing.expectEqual(@as(usize, 1), editor.draft.atoms.items.len);
    try std.testing.expectEqualStrings("\u{200B}[Paste #1: 11 lines]\u{200B}", editor.visible());
    try expectExpanded(&editor, eleven_lines);
}

test "a waiting message that returns between paste chunks keeps the complete paste" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    try editor.paste(ten_lines, false);
    try editor.prependText("waiting");
    try editor.paste("\nk", true);
    try expectExpanded(&editor, "waiting\n" ++ eleven_lines);
}

test "multiple atoms mixed with ordinary text expand in document order" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    try editor.insert("A");
    try pasteWhole(&editor, eleven_lines);
    try editor.insert("B");
    try pasteWhole(&editor, core.text.repeat("z", 1001));
    try editor.insert("C");
    try std.testing.expectEqual(@as(usize, 2), editor.draft.atoms.items.len);
    try std.testing.expectEqualStrings(
        "A\u{200B}[Paste #1: 11 lines]\u{200B}B\u{200B}[Paste #2: 1001 bytes]\u{200B}C",
        editor.visible(),
    );
    try expectExpanded(&editor, "A" ++ eleven_lines ++ "B" ++ core.text.repeat("z", 1001) ++ "C");
}

test "arbitrary payload bytes round-trip through expansion exactly" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    const payload =
        core.text.repeat("tab\tesc\x1b bad\xff\xfe text [paste #99 +5 lines] literal\n", 40);
    try pasteWhole(&editor, payload);
    try std.testing.expectEqual(@as(usize, 1), editor.draft.atoms.items.len);
    try editor.insert(">");
    try expectExpanded(&editor, payload ++ ">");
}

test "a typed marker-looking string stays literal and never expands" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    const typed = "[paste #1 +11 lines]";
    try editor.insert(typed);
    try std.testing.expectEqual(@as(usize, 0), editor.draft.atoms.items.len);
    try std.testing.expectEqualStrings(typed, editor.visible());
    try expectExpanded(&editor, typed);
    editor.moveEnd();
    editor.backspace();
    try std.testing.expectEqualStrings("[paste #1 +11 lines", editor.visible());
}

test "paste IDs are stable across deletion and never reused" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    try pasteWhole(&editor, eleven_lines);
    try editor.insert("mid");
    try pasteWhole(&editor, eleven_lines);
    try std.testing.expectEqualStrings(
        comptime elevenLinesMarker(1) ++ "mid" ++ elevenLinesMarker(2),
        editor.visible(),
    );

    editor.moveHome();
    editor.moveRight();
    editor.backspace();
    try std.testing.expectEqualStrings(comptime "mid" ++ elevenLinesMarker(2), editor.visible());

    editor.moveEnd();
    try pasteWhole(&editor, eleven_lines);
    try std.testing.expectEqualStrings(
        comptime "mid" ++ elevenLinesMarker(2) ++ elevenLinesMarker(3),
        editor.visible(),
    );

    editor.clear();
    try pasteWhole(&editor, eleven_lines);
    try std.testing.expectEqualStrings(elevenLinesMarker(4), editor.visible());
}

fn elevenLinesMarker(comptime id: u64) []const u8 {
    return std.fmt.comptimePrint("\u{200B}[Paste #{d}: 11 lines]\u{200B}", .{id});
}

test "counter exhaustion leaves the draft unchanged" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    try editor.insert("keep");
    editor.paste_id_next = std.math.maxInt(u64);
    try std.testing.expectError(error.PasteIdExhausted, editor.paste(eleven_lines, true));
    try std.testing.expectEqualStrings("keep", editor.visible());
    try std.testing.expectEqual(@as(usize, 0), editor.draft.atoms.items.len);
    try std.testing.expectEqual(@as(usize, 4), editor.caret);
}

test "left and right cross a marker in one step" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    try editor.insert("ab");
    try pasteWhole(&editor, eleven_lines);
    try editor.insert("cd");
    const atom = editor.draft.atoms.items[0];
    try std.testing.expectEqual(@as(usize, 2), atom.start);

    editor.moveHome();
    editor.moveRight();
    editor.moveRight();
    try std.testing.expectEqual(atom.start, editor.caret);
    editor.moveRight();
    try std.testing.expectEqual(atom.end, editor.caret);
    editor.moveLeft();
    try std.testing.expectEqual(atom.start, editor.caret);
}

test "backspace deletes a whole marker and leaves neighbours intact" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    try editor.insert("ab");
    try pasteWhole(&editor, eleven_lines);
    try editor.insert("cd");
    editor.moveLeft();
    editor.moveLeft();
    try std.testing.expectEqual(editor.draft.atoms.items[0].end, editor.caret);
    editor.backspace();
    try std.testing.expectEqual(@as(usize, 0), editor.draft.atoms.items.len);
    try std.testing.expectEqualStrings("abcd", editor.visible());
    try expectExpanded(&editor, "abcd");
}

test "inserting on either edge of a marker shifts its range" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    try pasteWhole(&editor, eleven_lines);
    const span_len = editor.draft.atoms.items[0].end;

    editor.moveHome();
    try editor.insert("<");
    try std.testing.expectEqual(@as(usize, 1), editor.draft.atoms.items[0].start);
    try std.testing.expectEqual(span_len + 1, editor.draft.atoms.items[0].end);

    editor.moveEnd();
    try editor.insert(">");
    try std.testing.expectEqual(@as(usize, 1), editor.draft.atoms.items[0].start);
    try std.testing.expectEqual(span_len + 1, editor.draft.atoms.items[0].end);
    try expectExpanded(&editor, "<" ++ eleven_lines ++ ">");
}

test "deleting a marker between combining text re-clamps the boundary" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    try editor.insert("e");
    try pasteWhole(&editor, eleven_lines);
    try editor.insert("\u{0301}");
    editor.moveLeft();
    try std.testing.expectEqual(editor.draft.atoms.items[0].end, editor.caret);
    editor.backspace();
    try std.testing.expectEqualStrings("e\u{0301}", editor.visible());
    try std.testing.expectEqual(editor.visible().len, editor.caret);
    try expectExpanded(&editor, "e\u{0301}");
}

test "marker guards keep both edges legal between combining marks" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    try editor.insert("\u{0301}");
    try pasteWhole(&editor, eleven_lines);
    try editor.insert("\u{0301}");
    const atom = editor.draft.atoms.items[0];
    editor.moveLeft();
    try std.testing.expectEqual(atom.end, editor.caret);
    editor.moveLeft();
    try std.testing.expectEqual(atom.start, editor.caret);
    try expectExpanded(&editor, "\u{0301}" ++ eleven_lines ++ "\u{0301}");
}

test "vertical movement counts a marker as one logical column" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    try editor.insert("abc\n");
    try pasteWhole(&editor, eleven_lines);
    try editor.insert("\ndef");
    const atom = editor.draft.atoms.items[0];

    try moveCaretTo(&editor, 2);
    editor.moveDown(80);
    try std.testing.expectEqual(atom.end, editor.caret);
    try std.testing.expectEqual(@as(?usize, 2), editor.goal_column);

    try moveCaretTo(&editor, editor.visible().len - 1);
    editor.moveUp(80);
    try std.testing.expectEqual(atom.end, editor.caret);
}

test "vertical movement lands in the text after a leading marker" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    try editor.insert("This\n");
    try pasteWhole(&editor, eleven_lines);
    try editor.insert(" foo");
    const atom = editor.draft.atoms.items[0];

    try moveCaretTo(&editor, 4);
    editor.moveDown(80);
    try std.testing.expectEqual(atom.end + 3, editor.caret);
    try std.testing.expectEqualStrings(" fo", editor.visible()[atom.end .. atom.end + 3]);
}

test "vertical movement departs a row-leading marker as one column" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    try editor.insert("ab\n");
    try pasteWhole(&editor, eleven_lines);
    try editor.insert("cd");
    const atom = editor.draft.atoms.items[0];

    try moveCaretTo(&editor, atom.end);
    editor.moveUp(80);
    try std.testing.expectEqual(@as(usize, 1), editor.caret);

    try moveCaretTo(&editor, 1);
    editor.moveDown(80);
    try std.testing.expectEqual(atom.end, editor.caret);
}

test "vertical movement treats a mid-line marker as one column" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    try editor.insert("xxxxxxxx\nab");
    try pasteWhole(&editor, eleven_lines);
    try editor.insert("cd");
    const atom = editor.draft.atoms.items[0];

    try moveCaretTo(&editor, 3);
    editor.moveDown(80);
    try std.testing.expectEqual(atom.end, editor.caret);

    editor.moveHome();
    try moveCaretTo(&editor, 4);
    editor.moveDown(80);
    try std.testing.expectEqual(atom.end + 1, editor.caret);
}

test "moving down to column zero reaches a marker at the native wrap boundary" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    const prefix = "one two";
    try editor.insert(prefix);
    try pasteWhole(&editor, eleven_lines);
    editor.moveHome();
    editor.moveDown(prefix.len);
    try std.testing.expectEqual(prefix.len, editor.caret);
    editor.moveRight();
    try std.testing.expectEqual(editor.visible().len, editor.caret);
}

test "Up stops before a marker that extends past the target row" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    try pasteWhole(&editor, "\t");
    try pasteWhole(&editor, eleven_lines);
    try editor.insert(" abcdefgh");
    editor.moveUp(24);
    try std.testing.expectEqual(1, editor.caret);
    editor.backspace();
    try expectExpanded(&editor, eleven_lines ++ " abcdefgh");
}

test "vertical movement skips a row entirely inside a paste marker in either direction" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    try pasteWhole(&editor, eleven_lines);
    const end = editor.caret;
    try editor.insert("abc");
    editor.moveUp(8);
    try std.testing.expectEqual(0, editor.caret);
    editor.moveDown(8);
    try std.testing.expectEqual(end, editor.caret);
}

test "repeated vertical steps cross a marker wider than the terminal" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    try editor.insert("ab\n");
    try pasteWhole(&editor, eleven_lines);
    try editor.insert("\ncd");
    const atom = editor.draft.atoms.items[0];

    try moveCaretTo(&editor, 1);
    var reached_end = false;
    for (0..8) |_| {
        editor.moveDown(5);
        try std.testing.expect(editor.caret <= atom.start or editor.caret >= atom.end);
        if (editor.caret == atom.end) reached_end = true;
    }
    try std.testing.expect(reached_end);
}

test "repeated vertical steps climb above a marker wider than the terminal" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    try editor.insert("ab\n");
    try pasteWhole(&editor, eleven_lines);
    try editor.insert("\ncd");
    const atom = editor.draft.atoms.items[0];

    editor.moveEnd();
    var reached_start = false;
    for (0..8) |_| {
        editor.moveUp(5);
        try std.testing.expect(editor.caret <= atom.start or editor.caret >= atom.end);
        if (editor.caret == atom.start) reached_start = true;
    }
    try std.testing.expect(reached_start);
}

test "vertical movement stops before a wide grapheme that the goal column splits" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    try editor.insert("ab\n\u{4F60}c");
    try moveCaretTo(&editor, 1);
    editor.moveDown(80);
    try std.testing.expectEqual(@as(usize, 3), editor.caret);
}

test "a marker wider than the terminal wraps but stays one atom" {
    const gpa = std.testing.allocator;
    var editor = Editor.init(gpa);
    defer editor.deinit();
    try pasteWhole(&editor, eleven_lines);
    const atom = editor.draft.atoms.items[0];
    const size: terminal.View.Size = .{ .columns = 12, .rows = 24 };
    editor.reflow(size, size.rows);
    const painted = try rendered(gpa, &editor, size);
    defer gpa.free(painted);
    const plain = try terminal.testing.plainText(gpa, painted);
    defer gpa.free(plain);
    try testing.expectShows(plain, &.{"\r\n[Paste #1: 11 lines]\r\n"});
    try std.testing.expectEqual(2, std.mem.count(u8, painted, role.sequence(.accent)));
    try expectCaretAt(&editor, size, .{ .row = 2, .column = 8 });
    editor.moveHome();
    editor.moveRight();
    try std.testing.expectEqual(atom.end, editor.caret);
    try expectExpanded(&editor, eleven_lines);
}

test "the caret between two markers shows on its row" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    try pasteWhole(&editor, eleven_lines);
    try editor.insert("\nmiddle\n");
    try pasteWhole(&editor, eleven_lines);
    try moveCaretTo(&editor, editor.draft.atoms.items[0].end + 4);
    const size: terminal.View.Size = .{ .columns = 80, .rows = 20 };
    editor.reflow(size, size.rows);
    try expectCaretAt(&editor, size, .{ .row = 2, .column = 3 });
}

test "marker guards are zero-column and absent from expanded output" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    try pasteWhole(&editor, eleven_lines);
    try std.testing.expectEqual(@as(usize, 20), terminal.width.ofText(editor.visible()));
    const text = try editor.expanded(.submission);
    defer std.testing.allocator.free(text);
    try testing.expectHides(text, &.{terminal.width.grapheme_boundary});
    try std.testing.expectEqualStrings(eleven_lines, text);
}

test "expanded whole-prompt trimming matches literal trimming, guards aside" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    try editor.insert("  ");
    try pasteWhole(&editor, "  " ++ core.text.repeat("y", 1001) ++ "  ");
    try editor.insert("  ");
    try expectExpanded(&editor, core.text.repeat("y", 1001));
    try std.testing.expect(!editor.blank());
}

test "a placeholder-only prompt is nonblank and sends its payload" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    try pasteWhole(&editor, eleven_lines);
    try std.testing.expect(!editor.blank());
    const text = try editor.expanded(.submission);
    defer std.testing.allocator.free(text);
    try std.testing.expect(editor.blank() == (text.len == 0));
    try std.testing.expectEqualStrings(eleven_lines, text);

    editor.clear();
    try pasteWhole(&editor, core.text.repeat(" ", 1001));
    try std.testing.expect(editor.blank());
}

test "an expanded send copy is independent of clearing the editor" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    try editor.insert("A");
    try pasteWhole(&editor, eleven_lines);
    try editor.insert("B");
    const text = try editor.expanded(.submission);
    defer std.testing.allocator.free(text);
    editor.clear();
    try std.testing.expectEqual(@as(usize, 0), editor.draft.atoms.items.len);
    try std.testing.expectEqualStrings("A" ++ eleven_lines ++ "B", text);
}

test "a large paste releases every partial allocation" {
    try std.testing.checkAllAllocationFailures(
        core.testing.no_resize_allocator,
        checkPasteAllocations,
        .{},
    );
}

fn checkPasteAllocations(gpa: std.mem.Allocator) !void {
    var editor: Editor = .init(gpa);
    defer editor.deinit();
    try editor.insert("keep");
    try editor.paste(eleven_lines, true);
    const text = try editor.expanded(.submission);
    defer gpa.free(text);
    try std.testing.expectEqualStrings("keep" ++ eleven_lines, text);
}

test render {
    const gpa = std.testing.allocator;
    var editor = Editor.init(gpa);
    defer editor.deinit();
    try editor.insert("hi");
    try std.testing.expectEqual(@as(usize, 3), editor.rows(.{ .columns = 80, .rows = 24 }, 24));
    try expectCaretAt(&editor, .{ .columns = 80, .rows = 24 }, .{ .row = 1, .column = 2 });

    const painted = try rendered(gpa, &editor, .{ .columns = 80, .rows = 24 });
    defer gpa.free(painted);
    try testing.expectShows(painted, &.{"hi"});
    try testing.expectShows(painted, &.{"─"});
    for ([_][]const u8{ "┌", "┐", "│", "└", "┘" }) |glyph|
        try testing.expectHides(painted, &.{glyph});
    try testing.expectHides(painted, &.{"━"});
    try testing.expectShows(painted, &.{terminal.escape.cursor_show});
}

test "a marker renders its label into the input area" {
    const gpa = std.testing.allocator;
    var editor = Editor.init(gpa);
    defer editor.deinit();
    try pasteWhole(&editor, eleven_lines);
    const painted = try rendered(gpa, &editor, .{ .columns = 80, .rows = 24 });
    defer gpa.free(painted);
    try testing.expectShows(painted, &.{"[Paste #1: 11 lines]"});
}

test "a marker paints in the accent role between plain text" {
    const gpa = std.testing.allocator;
    var editor = Editor.init(gpa);
    defer editor.deinit();
    try editor.insert("ab");
    try pasteWhole(&editor, eleven_lines);
    try editor.insert("cd [Paste #2: 1 lines]");
    const painted = try rendered(gpa, &editor, .{ .columns = 80, .rows = 24 });
    defer gpa.free(painted);
    const row = comptime "ab" ++ role.sequence(.accent) ++ "\u{200B}[Paste #1: 11 lines]\u{200B}" ++
        "\x1b[0mcd [Paste #2: 1 lines]\r\n";
    try testing.expectShows(painted, &.{row});
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, painted, role.sequence(.accent)));
}

test "the caret before a newline at the right margin underlines the last cell" {
    const gpa = std.testing.allocator;
    const size: terminal.View.Size = .{ .columns = 8, .rows = 24 };
    const cases = [_]struct { text: []const u8, last: []const u8, shown: []const u8 }{
        .{ .text = "a\t\nb", .last = " ", .shown = "a       \r\nb" },
        .{ .text = "12345678\nb", .last = "8", .shown = "12345678\r\nb" },
        .{ .text = "123456你\r\nb", .last = "你", .shown = "123456你\r\nb" },
    };
    for (cases) |case| {
        var editor = Editor.init(gpa);
        defer editor.deinit();
        try pasteWhole(&editor, case.text);
        editor.moveLeft();
        try expectCaretAt(&editor, size, .{ .row = 2, .column = 0 });
        editor.moveLeft();
        try expectCaretAt(&editor, size, .{ .row = 1, .column = 7 });
        const painted = try rendered(gpa, &editor, size);
        defer gpa.free(painted);
        const cue = try gpa.print("\x1b[4m{s}\x1b[0m", .{case.last});
        defer gpa.free(cue);
        try testing.expectShows(painted, &.{cue});
        const plain = try terminal.testing.plainText(gpa, painted);
        defer gpa.free(plain);
        try testing.expectShows(plain, &.{case.shown});
        editor.moveLeft();
        const before = try rendered(gpa, &editor, size);
        defer gpa.free(before);
        try testing.expectHides(before, &.{"\x1b[4m"});
    }
}

test "a full-width line reserves an empty trailing row for the wrapped caret" {
    const gpa = std.testing.allocator;
    var editor = Editor.init(gpa);
    defer editor.deinit();
    try editor.insert("abc");
    editor.reflow(.{ .columns = 3, .rows = 24 }, 24);

    try std.testing.expectEqual(@as(usize, 4), editor.rows(.{ .columns = 3, .rows = 24 }, 24));
    try expectCaretAt(&editor, .{ .columns = 3, .rows = 24 }, .{ .row = 2, .column = 0 });
    try std.testing.expectEqual(@as(usize, 4), try renderedRows(gpa, &editor, 3));

    editor.moveLeft();
    editor.reflow(.{ .columns = 3, .rows = 24 }, 24);
    try std.testing.expectEqual(@as(usize, 3), editor.rows(.{ .columns = 3, .rows = 24 }, 24));
    try expectCaretAt(&editor, .{ .columns = 3, .rows = 24 }, .{ .row = 1, .column = 2 });
    try std.testing.expectEqual(@as(usize, 3), try renderedRows(gpa, &editor, 3));
}

test "an open input preserves a wide grapheme without side glyphs" {
    const gpa = std.testing.allocator;
    var editor = Editor.init(gpa);
    defer editor.deinit();
    try editor.insert("你");

    const size: terminal.View.Size = .{ .columns = 3, .rows = 24 };
    editor.reflow(size, size.rows);
    try std.testing.expectEqual(@as(usize, 3), editor.rows(size, size.rows));
    try expectCaretAt(&editor, size, .{ .row = 1, .column = 2 });
    const painted = try rendered(gpa, &editor, size);
    defer gpa.free(painted);
    try testing.expectShows(painted, &.{"你"});
    for ([_][]const u8{ "┌", "┐", "│", "└", "┘" }) |glyph|
        try testing.expectHides(painted, &.{glyph});
}

test "a copy of the draft keeps spaces and explicit breaks across native wraps and resizes" {
    const gpa = std.testing.allocator;
    var editor = Editor.init(gpa);
    defer editor.deinit();
    try editor.insert("aaa  bbbb\nend ");
    for ([_]usize{ 5, 8, 24 }) |columns| {
        const size: terminal.View.Size = .{ .columns = columns, .rows = 24 };
        editor.reflow(size, size.rows);
        const painted = try rendered(gpa, &editor, size);
        defer gpa.free(painted);
        const plain = try terminal.testing.plainText(gpa, painted);
        defer gpa.free(plain);
        try testing.expectShows(plain, &.{"\r\naaa  bbbb\r\nend \r\n"});
        try expectCaretAt(&editor, size, .{ .row = if (columns < 9) 3 else 2, .column = 4 });
    }
}

test "a pasted tab uses terminal stops for display and vertical movement" {
    const gpa = std.testing.allocator;
    var editor = Editor.init(gpa);
    defer editor.deinit();
    const size: terminal.View.Size = .{ .columns = 10, .rows = 24 };
    const text = "a\tbcd\n123456789";
    try pasteWhole(&editor, text);
    editor.reflow(size, size.rows);
    const painted = try rendered(gpa, &editor, size);
    defer gpa.free(painted);
    try testing.expectShows(painted, &.{"\r\na       bcd\r\n123456789\r\n"});
    try moveCaretTo(&editor, 2);
    try expectCaretAt(&editor, size, .{ .row = 1, .column = 8 });
    editor.moveDown(size.columns);
    try expectCaretAt(&editor, size, .{ .row = 2, .column = 1 });
    editor.moveDown(size.columns);
    try expectCaretAt(&editor, size, .{ .row = 3, .column = 8 });
    editor.moveUp(size.columns);
    editor.moveUp(size.columns);
    try std.testing.expectEqual(2, editor.caret);
    try expectExpanded(&editor, text);
}

test "activity crosses the frame edges without changing the editor height" {
    const gpa = std.testing.allocator;
    var editor = Editor.init(gpa);
    defer editor.deinit();
    try editor.insert("hi");
    const size: terminal.View.Size = .{ .columns = 40, .rows = 24 };

    const first = try renderedWithOptions(gpa, &editor, size, &.{
        .viewport_rows = size.rows,
        .activity = .{ .tick = 0 },
    });
    defer gpa.free(first);
    const second = try renderedWithOptions(gpa, &editor, size, &.{
        .viewport_rows = size.rows,
        .activity = .{ .tick = 3 },
    });
    defer gpa.free(second);

    try testing.expectShows(first, &.{"━"});
    for ([_][]const u8{ "┌", "┐", "│", "└", "┘", "┃" }) |glyph|
        try testing.expectHides(first, &.{glyph});
    try std.testing.expect(!std.mem.eql(u8, first, second));
    try std.testing.expectEqual(
        std.mem.count(u8, first, "\r\n"),
        std.mem.count(u8, second, "\r\n"),
    );
}

fn rendered(gpa: std.mem.Allocator, editor: *const Editor, size: terminal.View.Size) ![]u8 {
    return renderedWithOptions(gpa, editor, size, &.{ .viewport_rows = size.rows });
}

fn renderedWithOptions(
    gpa: std.mem.Allocator,
    editor: *const Editor,
    size: terminal.View.Size,
    options: *const paint.RenderOptions,
) ![]u8 {
    var rig: testing.Rig = undefined;
    rig.init(gpa);
    defer rig.deinit();
    const placement = try rig.begin(&.{ .columns = size.columns, .rows = size.rows, .pages = 4 });
    try editor.render(&placement, options, size.rows);
    return gpa.dupe(u8, try rig.painted());
}

fn renderedRows(gpa: std.mem.Allocator, editor: *const Editor, columns: usize) !usize {
    const painted = try rendered(gpa, editor, .{ .columns = columns, .rows = 24 });
    defer gpa.free(painted);
    return testing.paintedRows(painted);
}

fn expectCaretAt(
    editor: *const Editor,
    size: terminal.View.Size,
    expected: terminal.View.Caret,
) !void {
    const gpa = std.testing.allocator;
    const painted = try rendered(gpa, editor, size);
    defer gpa.free(painted);
    var emulator: terminal.testing.Emulator = try .init(gpa, size.columns);
    defer emulator.deinit();
    try emulator.feed(painted);
    try emulator.expectCaret(&.{
        .frame_len = editor.rows(size, size.rows),
        .row = expected.row,
        .column = expected.column,
    });
}

test "caret sits on the empty row after a trailing newline" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    try editor.insert("a\n");
    try std.testing.expectEqual(@as(usize, 4), editor.rows(.{ .columns = 80, .rows = 24 }, 24));
    try expectCaretAt(&editor, .{ .columns = 80, .rows = 24 }, .{ .row = 2, .column = 0 });
}

test "caret occupies a blank row between two newlines" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    try editor.insert("a\n\nb");
    editor.moveLeft();
    editor.moveLeft();
    try std.testing.expectEqual(@as(usize, 5), editor.rows(.{ .columns = 80, .rows = 24 }, 24));
    try expectCaretAt(&editor, .{ .columns = 80, .rows = 24 }, .{ .row = 2, .column = 0 });
}

test "consecutive newlines each add an occupiable row" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    try editor.insert("\n\n");
    try expectCaretAt(&editor, .{ .columns = 80, .rows = 24 }, .{ .row = 3, .column = 0 });
}

test "pasted Unicode separators keep the caret and Backspace on the displayed lines" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    const size: terminal.View.Size = .{ .columns = 20, .rows = 24 };
    const prefix = "a\u{2028}\u{2029}";
    try pasteWhole(&editor, prefix ++ "muted");
    const painted = try rendered(std.testing.allocator, &editor, size);
    defer std.testing.allocator.free(painted);
    try testing.expectShows(painted, &.{"\r\na\r\n\r\nmuted\r\n"});
    try expectCaretAt(&editor, size, .{ .row = 3, .column = 5 });
    editor.backspace();
    try expectExpanded(&editor, prefix ++ "mute");
    try expectCaretAt(&editor, size, .{ .row = 3, .column = 4 });

    editor.moveUp(size.columns);
    editor.moveUp(size.columns);
    try expectCaretAt(&editor, size, .{ .row = 1, .column = 1 });
    editor.moveDown(size.columns);
    try expectCaretAt(&editor, size, .{ .row = 2, .column = 0 });
    editor.backspace();
    try expectExpanded(&editor, "a\u{2029}mute");
    try expectCaretAt(&editor, size, .{ .row = 1, .column = 1 });
}

test "moveUp and moveDown across newline lines" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    try editor.insert("hello\nworld");
    try moveCaretTo(&editor, 3);
    editor.moveDown(80);
    try std.testing.expectEqual(@as(usize, 9), editor.caret);
    editor.moveUp(80);
    try std.testing.expectEqual(@as(usize, 3), editor.caret);
}

test "moveUp and moveDown across wrapped continuation rows" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    try editor.insert("abcdef");
    try moveCaretTo(&editor, 1);
    editor.moveDown(3);
    try std.testing.expectEqual(@as(usize, 4), editor.caret);
    editor.moveUp(3);
    try std.testing.expectEqual(@as(usize, 1), editor.caret);
}

test "the caret follows a word across a native wrap" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    try editor.insert("aaa bbbb");
    const columns = 5;
    const size: terminal.View.Size = .{ .columns = columns, .rows = 24 };
    try std.testing.expectEqual(@as(usize, 4), editor.rows(size, size.rows));

    try moveCaretTo(&editor, 6);
    try expectCaretAt(&editor, size, .{ .row = 2, .column = 1 });
    editor.moveUp(columns);
    try std.testing.expectEqual(@as(usize, 1), editor.caret);
    editor.moveDown(columns);
    try std.testing.expectEqual(@as(usize, 6), editor.caret);
}

test "a step up stops before a wide grapheme that wrapped early" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    const text = "abcd你ab";
    try editor.insert(text);
    const columns = 5;
    const size: terminal.View.Size = .{ .columns = columns, .rows = 24 };
    try expectCaretAt(&editor, size, .{ .row = 2, .column = 4 });
    editor.moveUp(columns);
    try std.testing.expectEqual(@as(usize, 3), editor.caret);
    try expectCaretAt(&editor, size, .{ .row = 1, .column = 3 });
    editor.moveDown(columns);
    try std.testing.expectEqual(text.len, editor.caret);
    editor.moveUp(columns);
    editor.moveUp(columns);
    try std.testing.expectEqual(@as(usize, 0), editor.caret);
}

test "moveUp off the top row jumps to the start and clears the goal" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    try editor.insert("abcdef\nxyz\nghijkl");
    try moveCaretTo(&editor, 16);
    editor.moveUp(80);
    editor.moveUp(80);
    try std.testing.expectEqual(@as(usize, 5), editor.caret);
    try std.testing.expectEqual(@as(?usize, 5), editor.goal_column);
    editor.moveUp(80);
    try std.testing.expectEqual(@as(usize, 0), editor.caret);
    try std.testing.expectEqual(@as(?usize, null), editor.goal_column);
}

test "moveDown off the bottom row jumps to the end and clears the goal" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    try editor.insert("abcdef\nxyz\nghijkl");
    try moveCaretTo(&editor, 1);
    editor.moveDown(80);
    editor.moveDown(80);
    try std.testing.expectEqual(@as(usize, 12), editor.caret);
    try std.testing.expectEqual(@as(?usize, 1), editor.goal_column);
    editor.moveDown(80);
    try std.testing.expectEqual(@as(usize, 17), editor.caret);
    try std.testing.expectEqual(@as(?usize, null), editor.goal_column);
}

test "vertical movement keeps a sticky goal column across a shorter row" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    try editor.insert("abcdef\nxy\nghijkl");
    try moveCaretTo(&editor, 5);
    editor.moveDown(80);
    try std.testing.expectEqual(@as(usize, 9), editor.caret);
    editor.moveDown(80);
    try std.testing.expectEqual(@as(usize, 15), editor.caret);
    editor.moveUp(80);
    try std.testing.expectEqual(@as(usize, 9), editor.caret);
    editor.moveUp(80);
    try std.testing.expectEqual(@as(usize, 5), editor.caret);
}

test "a horizontal move resets the vertical goal column" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    try editor.insert("abcdef\nxy\nghijkl");
    try moveCaretTo(&editor, 5);
    editor.moveDown(80);
    editor.moveLeft();
    editor.moveDown(80);
    try std.testing.expectEqual(@as(usize, 11), editor.caret);
}

test "an edit resets the vertical goal column" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    try editor.insert("abcdef\nxy\nghijkl");
    try moveCaretTo(&editor, 5);
    editor.moveDown(80);
    try editor.insert("z");
    editor.moveDown(80);
    try std.testing.expectEqual(@as(usize, 14), editor.caret);
}

test "moving right across blank lines does not skip rows" {
    var editor = Editor.init(std.testing.allocator);
    defer editor.deinit();
    try editor.insert("a\n\nb");
    editor.moveHome();
    const expected = [_]terminal.View.Caret{
        .{ .row = 1, .column = 0 },
        .{ .row = 1, .column = 1 },
        .{ .row = 2, .column = 0 },
        .{ .row = 3, .column = 0 },
        .{ .row = 3, .column = 1 },
    };
    for (expected) |caret| {
        try expectCaretAt(&editor, .{ .columns = 80, .rows = 24 }, caret);
        editor.moveRight();
    }
}

test "a tall body caps its rows and scrolls the window to keep the caret in view" {
    const gpa = std.testing.allocator;
    var editor = Editor.init(gpa);
    defer editor.deinit();
    try editor.insert("l0\nl1\nl2\nl3\nl4\nl5\nl6\nl7\nl8\nl9");
    const size: terminal.View.Size = .{ .columns = 80, .rows = 20 };
    editor.reflow(size, size.rows);
    try std.testing.expectEqual(@as(usize, 8), editor.rows(size, size.rows));
    const bottom = try rendered(gpa, &editor, size);
    defer gpa.free(bottom);
    try testing.expectShows(bottom, &.{"↑4"});
    try testing.expectHides(bottom, &.{comptime role.sequence(.muted) ++ " ↓"});
    try expectCaretAt(&editor, size, .{ .row = 6, .column = 2 });

    for (0..9) |_| editor.moveUp(80);
    editor.reflow(size, size.rows);
    const top = try rendered(gpa, &editor, size);
    defer gpa.free(top);
    try testing.expectHides(top, &.{comptime role.sequence(.muted) ++ " ↑"});
    try testing.expectShows(top, &.{"↓4"});
    try expectCaretAt(&editor, size, .{ .row = 1, .column = 2 });
}

test "a scrolled draft starts a separate line below the frame and keeps soft wraps" {
    const gpa = std.testing.allocator;
    var editor = Editor.init(gpa);
    defer editor.deinit();
    const size: terminal.View.Size = .{ .columns = 4, .rows = 5 };
    try editor.insert("0123456789abcdefgh");
    editor.reflow(size, size.rows);
    const painted = try rendered(gpa, &editor, size);
    defer gpa.free(painted);
    try testing.expectShows(painted, &.{"\r\n89abcdefgh\r\n"});
    try expectCaretAt(&editor, size, .{ .row = 3, .column = 2 });
    editor.moveHome();
    editor.reflow(size, size.rows);
    const top = try rendered(gpa, &editor, size);
    defer gpa.free(top);
    try testing.expectShows(top, &.{"\r\n0123456789ab\r\n"});
    try expectCaretAt(&editor, size, .{ .row = 1, .column = 0 });
}

test "the frame edges report the rows scrolled out of view" {
    const gpa = std.testing.allocator;
    var editor = Editor.init(gpa);
    defer editor.deinit();
    try editor.insert("l0\nl1\nl2\nl3\nl4\nl5\nl6\nl7\nl8\nl9");
    for (0..3) |_| editor.moveUp(80);
    editor.reflow(.{ .columns = 80, .rows = 20 }, 20);

    const painted = try rendered(gpa, &editor, .{ .columns = 40, .rows = 20 });
    defer gpa.free(painted);
    try testing.expectShows(painted, &.{"↑1"});
    try testing.expectShows(painted, &.{"↓3"});
    try testing.expectShows(painted, &.{"l6"});
    try testing.expectHides(painted, &.{"l0"});
    try testing.expectHides(painted, &.{"l9"});
}

test "prependText puts the text and a line break before a draft and fills a blank editor" {
    const gpa = std.testing.allocator;
    var editor = Editor.init(gpa);
    defer editor.deinit();
    const payload = core.text.repeat("line\n", 15);
    try editor.paste(payload, true);
    try editor.insert("draft");
    try editor.prependText("");
    try std.testing.expect(std.mem.startsWith(u8, editor.visible(), "\u{200B}[Paste #1"));

    try editor.prependText("refused");
    const text = try editor.expanded(.submission);
    defer gpa.free(text);
    try std.testing.expectEqualStrings("refused\n" ++ payload ++ "draft", text);
    try std.testing.expectEqual(editor.visible().len, editor.caret);

    editor.clear();
    try editor.insert(" \n");
    try editor.prependText("refused");
    try std.testing.expectEqualStrings("refused", editor.visible());
    try std.testing.expectEqual(editor.visible().len, editor.caret);
}
