const std = @import("std");
const application = @import("application");

const terminal = @import("terminal");

const Transcript = @import("Transcript.zig");
const ui = @import("ui/root.zig");

const id_page = std.math.maxInt(usize);
const id_input = id_page - 1;
const id_status = id_page - 2;
const id_work = id_page - 3;
const status_rows = 1;

pub const Scene = union(enum) {
    conversation: Conversation,
    page: *const ui.Page,

    const Conversation = struct {
        window_pages: usize,
        repaint: bool = false,
        transcript: *Transcript,
        tail: Tail,
        status: *const ui.status.Info,
    };
};

pub const Tail = union(enum) {
    prompt: Prompt,
    turn: Turn,
    picking: Picking,

    const Prompt = struct {
        caption: ?ui.Caption,
        editor: *const ui.Editor,
    };

    const Picking = struct {
        picker: *const ui.Picker,
        activity: ?ui.paint.Activity,
    };

    const Turn = struct {
        work: ?Work,
        activity: ?ui.paint.Activity,
        caption: ?ui.Caption,
        editor: *const ui.Editor,
    };
};

pub const Work = struct {
    box: ui.paint.Box,
    track: *Track,
    details: *const ui.WorkDetails = &.{},
};

pub const Track = struct {
    changed: bool = false,
    epoch: ?u64 = null,
    command: ?ui.WorkDetails.RenderedCommand = null,

    pub fn shownCommandId(self: *const Track, view: *const terminal.View) ?u64 {
        const command = self.command orelse return null;
        if (!view.shows(.{ .id = id_work, .line = command.line })) return null;
        return command.id;
    }
};

const EditorPresentation = struct {
    editor: *const ui.Editor,
    activity: ?ui.paint.Activity,
    caption: ?ui.Caption,
    extra_rows: usize = 0,

    fn rows(self: *const EditorPresentation, size: terminal.View.Size) usize {
        const caption_rows = if (self.caption) |caption| caption.rows(size.columns) else 0;
        return caption_rows + self.editor.rows(size, editorRows(.{
            .viewport_rows = size.rows,
            .extra_rows = self.extra_rows,
        }));
    }

    fn render(
        self: *const EditorPresentation,
        placement: *const ui.paint.Placement,
        viewport_rows: usize,
    ) !void {
        const caption_rows = if (self.caption) |*caption|
            try caption.render(placement)
        else
            0;
        var editor_placement = placement.*;
        editor_placement.base = placement.base + caption_rows;
        try self.editor.render(&editor_placement, &.{
            .viewport_rows = viewport_rows,
            .activity = self.activity,
        }, editorRows(.{ .viewport_rows = viewport_rows, .extra_rows = self.extra_rows }));
    }
};

const Component = union(enum) {
    block: *ui.Block,
    work: Work,
    editor: EditorPresentation,
    picker: Tail.Picking,
    status: *const ui.status.Info,

    fn measure(self: *const Component, size: terminal.View.Size) usize {
        return switch (self.*) {
            .block => |block| block.rows(size.columns),
            .work => |*work| 1 + work.details.count,
            .editor => |presentation| presentation.rows(size),
            .status => status_rows,
            .picker => |picking| picking.picker.rows(size, pickerRows(size.rows)),
        };
    }

    fn render(
        self: *const Component,
        gpa: std.mem.Allocator,
        placement: *const ui.paint.Placement,
        viewport_rows: usize,
    ) !void {
        switch (self.*) {
            .block => |block| try block.render(gpa, placement),
            .work => |*work| {
                try ui.paint.box(placement, .text, &work.box);
                work.track.command = try work.details.render(placement);
            },
            .status => |info| try ui.status.render(placement, info),
            .editor => |presentation| try presentation.render(placement, viewport_rows),
            .picker => |picking| try picking.picker.render(placement, &.{
                .viewport_rows = viewport_rows,
                .activity = picking.activity,
            }, pickerRows(viewport_rows)),
        }
    }
};

const Slot = struct {
    component: Component,
    id: usize,
    leading_blank: bool,

    fn render(
        self: *const Slot,
        gpa: std.mem.Allocator,
        sink: *terminal.View.Sink,
        clip: *const struct {
            viewport_rows: usize,
            skip: usize,
            rows_max: usize = std.math.maxInt(usize),
        },
    ) !void {
        if (self.leading_blank and clip.skip == 0) {
            sink.begin();
            sink.end(.{ .id = self.id, .line = 0 });
        }
        try self.component.render(gpa, &.{
            .sink = sink,
            .id = self.id,
            .columns = sink.columns,
            .base = @intFromBool(self.leading_blank),
            .skip = clip.skip,
            .rows_max = clip.rows_max,
        }, clip.viewport_rows);
    }
};

pub fn pickerRows(viewport_rows: usize) usize {
    return @max(viewport_rows -| status_rows, 1);
}

pub fn extraRows(work: ?Work, caption: ?ui.Caption, columns: usize) usize {
    const details = if (work) |value| value.details.count else 0;
    return details + if (caption) |value| value.rows(columns) else 0;
}

pub fn editorRows(options: struct { viewport_rows: usize, extra_rows: usize = 0 }) usize {
    const gap_rows = 1;
    const work_rows = 1;
    const transcript_rows_shown = 1;
    const available = options.viewport_rows -| status_rows;
    const reserved = gap_rows + work_rows + gap_rows + transcript_rows_shown + options.extra_rows;
    return @max(@min(available, ui.paint.frame_edge_rows + 1), available -| reserved);
}

pub fn project(
    gpa: std.mem.Allocator,
    view: *terminal.View,
    size: terminal.View.Size,
    scene: *const Scene,
) !void {
    std.debug.assert(size.columns > 0 and size.rows > 0);
    switch (scene.*) {
        .conversation => try projectConversation(gpa, view, size, &scene.conversation),
        .page => |page| try projectPage(view, size, page),
    }
}

fn projectPage(view: *terminal.View, size: terminal.View.Size, page: *const ui.Page) !void {
    const sink = try view.beginFrame(.{ .columns = size.columns, .rows = size.rows }, 1);
    const placement: ui.paint.Placement = .{
        .sink = sink,
        .id = id_page,
        .columns = size.columns,
        .base = 0,
        .skip = 0,
    };
    try page.render(&placement, size);
    try view.render();
}

fn projectConversation(
    gpa: std.mem.Allocator,
    view: *terminal.View,
    size: terminal.View.Size,
    scene: *const Scene.Conversation,
) !void {
    std.debug.assert(scene.window_pages >= application.Settings.window_pages_min);
    std.debug.assert(scene.window_pages <= application.Settings.window_pages_max);
    const blocks = scene.transcript.block_list.items;
    const status_shown = size.rows > status_rows or scene.status.notice != null;
    const total = blocks.len + tailCount(&scene.tail) + @intFromBool(status_shown);
    const capacity = size.rows * scene.window_pages;

    var rows: usize = 0;
    var shown: usize = 0;
    var first_gap: usize = 0;
    while (shown < total and (scene.repaint or rows < capacity)) : (shown += 1) {
        const slot = slotAt(scene, .{ .index = total - 1 - shown, .columns = size.columns });
        first_gap = @intFromBool(slot.leading_blank);
        rows += first_gap + slot.component.measure(size);
    }
    var skip = if (!scene.repaint and rows > capacity) rows - capacity else 0;
    var start = total - shown;
    var repaint = scene.repaint;
    const hidden = start + @as(usize, @intFromBool(skip > first_gap));
    if (blocks.len < hidden) {
        if (workAt(&scene.tail, 0)) |work| {
            if (work.track.changed and work.track.epoch == view.resetEpoch()) repaint = true;
        }
    }
    var measured_all = scene.repaint;
    for (0..2) |pass| {
        if (repaint and !measured_all) {
            rows = 0;
            for (0..total) |index| {
                const slot = slotAt(scene, .{ .index = index, .columns = size.columns });
                rows += @intFromBool(slot.leading_blank) + slot.component.measure(size);
            }
            start = 0;
            skip = 0;
            measured_all = true;
        }
        const sink = if (pass > 0)
            try view.retryFrame(rows)
        else if (repaint)
            try view.beginRepaint(size, .{ .pages = scene.window_pages, .rows = rows })
        else
            try view.beginFrame(size, scene.window_pages);
        if (!repaint) try projectPrefix(gpa, view, size, scene, .{ .start = start, .skip = skip });
        for (blocks[0..@min(start, blocks.len)]) |*block| block.release(gpa);
        var index = start;
        while (index < total) : (index += 1) {
            const slot = slotAt(scene, .{ .index = index, .columns = size.columns });
            try slot.render(gpa, sink, &.{
                .viewport_rows = size.rows,
                .skip = if (index == start) skip else 0,
            });
        }
        if (!repaint and view.repaintRequired()) {
            repaint = true;
            continue;
        }
        try view.render();
        for (start..total) |slot_index| stampSlot(scene, slot_index, view.resetEpoch());
        scene.transcript.markProjected();
        return;
    }
    unreachable;
}

fn projectPrefix(
    gpa: std.mem.Allocator,
    view: *terminal.View,
    size: terminal.View.Size,
    scene: *const Scene.Conversation,
    clip: struct { start: usize, skip: usize },
) !void {
    const first = scene.transcript.firstChange(view.resetEpoch()) orelse return;
    if (first.index > clip.start) return;
    const count = scene.transcript.block_list.items.len;
    const end = @min(count, clip.start + @as(usize, @intFromBool(clip.skip > 0)));
    const omitted = try view.beginPrefix(first.index) orelse return;
    for (first.index..end) |index| {
        const slot = slotAt(scene, .{ .index = index, .columns = size.columns });
        const stop = if (index == clip.start)
            clip.skip
        else
            @intFromBool(slot.leading_blank) + slot.component.measure(size);
        const skip = if (index == first.index and first.same_block) omitted else 0;
        if (skip > stop) {
            view.resetScreen();
            break;
        }
        try slot.render(gpa, &view.sink, &.{
            .viewport_rows = size.rows,
            .skip = skip,
            .rows_max = stop - skip,
        });
        stampSlot(scene, index, view.resetEpoch());
    }
    try view.endPrefix(if (clip.start >= count) .{ .tail = id_work } else .adjacent);
}

fn stampSlot(scene: *const Scene.Conversation, index: usize, epoch: u64) void {
    const blocks = scene.transcript.block_list.items;
    if (index < blocks.len) return blocks[index].stampEpoch(epoch);
    const work = workAt(&scene.tail, index - blocks.len) orelse return;
    work.track.epoch = epoch;
}

fn workAt(tail: *const Tail, offset: usize) ?Work {
    if (offset > 0) return null;
    return switch (tail.*) {
        .turn => |turn| turn.work,
        .prompt, .picking => null,
    };
}

fn tailCount(tail: *const Tail) usize {
    return switch (tail.*) {
        .prompt, .picking => 1,
        .turn => |turn| if (turn.work == null) 1 else 2,
    };
}

fn slotAt(
    scene: *const Scene.Conversation,
    options: struct { index: usize, columns: usize },
) Slot {
    const index = options.index;
    const blocks = scene.transcript.block_list.items;
    if (index < blocks.len) return .{
        .component = .{ .block = &blocks[index] },
        .id = index,
        .leading_blank = index > 0 and blocks[index].rows(options.columns) > 0,
    };
    const offset = index - blocks.len;
    if (offset < tailCount(&scene.tail)) return tailSlot(&scene.tail, offset, options.columns);
    return .{ .component = .{ .status = scene.status }, .id = id_status, .leading_blank = false };
}

fn tailSlot(tail: *const Tail, offset: usize, columns: usize) Slot {
    switch (tail.*) {
        .prompt => |prompt| return editorSlot(&.{
            .editor = prompt.editor,
            .activity = null,
            .caption = prompt.caption,
        }),
        .picking => |picking| return .{
            .component = .{ .picker = picking },
            .id = id_input,
            .leading_blank = true,
        },
        .turn => |turn| {
            if (workAt(tail, offset)) |work| return .{
                .component = .{ .work = work },
                .id = id_work,
                .leading_blank = true,
            };
            return editorSlot(&.{
                .editor = turn.editor,
                .activity = turn.activity,
                .caption = turn.caption,
                .extra_rows = extraRows(turn.work, turn.caption, columns),
            });
        },
    }
}

fn editorSlot(presentation: *const EditorPresentation) Slot {
    return .{ .component = .{ .editor = presentation.* }, .id = id_input, .leading_blank = true };
}

test "projection stacks the transcript above the tail, newest at the bottom" {
    const gpa = std.testing.allocator;
    var rig: Rig = .init();
    defer rig.deinit();

    try rig.add(&.{ .intro = "introxx" });
    try rig.add(&.{ .user = "useryy" });
    try rig.add(&.{ .model = "replyzz" });

    const scene = rig.prompt(&.{});
    const painted = try projected(gpa, .{ .columns = 40, .rows = 24 }, &scene);
    defer gpa.free(painted);

    const intro = std.mem.find(u8, painted, "introxx").?;
    const user = std.mem.find(u8, painted, "useryy").?;
    const reply = std.mem.find(u8, painted, "replyzz").?;
    const footer = std.mem.find(u8, painted, "footerqq").?;
    try std.testing.expect(intro < user);
    try std.testing.expect(user < reply);
    try std.testing.expect(reply < footer);
    try std.testing.expect(ui.testing.paintedRows(painted) < 24);
}

test "user messages keep the gap before a model answer" {
    const gpa = std.testing.allocator;
    var rig: Rig = .init();
    defer rig.deinit();
    try rig.add(&.{ .user = "prompt" });
    try rig.add(&.{ .model = "answer" });
    const scene = rig.prompt(&.{});
    const painted = try projected(gpa, .{ .columns = 20, .rows = 24 }, &scene);
    defer gpa.free(painted);
    const plain = try terminal.testing.plainText(gpa, painted);
    defer gpa.free(plain);
    var rows = std.mem.splitScalar(u8, plain, '\n');
    for ([_][]const u8{ "", "prompt", "", "", "answer" }) |expected|
        try std.testing.expectEqualStrings(expected, std.mem.trim(u8, rows.next().?, "\r "));
}

const work_box: ui.paint.Box = .{
    .text = "workbox",
    .metadata = .{ .identity = .{ .end = "workbox".len } },
};

const test_status: ui.status.Info = .{
    .directory = "~/work",
    .branch = "main",
    .context_tokens = 0,
    .cache = null,
    .context_window = 1000,
    .model = "footerqq",
    .effort = "high",
    .account = "anthropic-claude",
    .quota = null,
    .credits = null,
};

fn projected(gpa: std.mem.Allocator, size: terminal.View.Size, scene: *const Scene) ![]u8 {
    var screen: ui.testing.Rig = undefined;
    screen.init(gpa);
    defer screen.deinit();
    try project(gpa, &screen.view, size, scene);
    return gpa.dupe(u8, screen.out.written());
}

const Rig = struct {
    editor: ui.Editor,
    transcript: Transcript,

    const PromptOptions = struct {
        window_pages: usize = application.Settings.window_pages_default,
        caption: ?ui.Caption = null,
    };

    const TurnOptions = struct {
        window_pages: usize = application.Settings.window_pages_default,
        work: ?Work = null,
        caption: ?ui.Caption = null,
    };

    fn init() Rig {
        const gpa = std.testing.allocator;
        return .{ .editor = .init(gpa), .transcript = .init(gpa) };
    }

    fn deinit(self: *Rig) void {
        self.transcript.deinit();
        self.editor.deinit();
    }

    fn add(self: *Rig, source: *const ui.Block.Source) !void {
        try self.transcript.append(source);
    }

    fn replace(self: *Rig, index: usize, source: *const ui.Block.Source) !void {
        self.transcript.replace(index, try .init(std.testing.allocator, source));
    }

    fn addModels(self: *Rig, first: usize, end: usize) !void {
        for (first..end) |index| {
            var buffer: [16]u8 = undefined;
            try self.add(&.{ .model = try std.mem.print(&buffer, "block{d}", .{index}) });
        }
    }

    fn prompt(self: *Rig, options: *const PromptOptions) Scene {
        return .{ .conversation = .{
            .window_pages = options.window_pages,
            .transcript = &self.transcript,
            .tail = .{ .prompt = .{ .caption = options.caption, .editor = &self.editor } },
            .status = &test_status,
        } };
    }

    fn turn(self: *Rig, options: *const TurnOptions) Scene {
        return .{ .conversation = .{
            .window_pages = options.window_pages,
            .transcript = &self.transcript,
            .tail = .{ .turn = .{
                .work = options.work,
                .activity = .{ .tick = 0 },
                .caption = options.caption,
                .editor = &self.editor,
            } },
            .status = &test_status,
        } };
    }
};

test "a turn tail shows its work row above the active editor" {
    const gpa = std.testing.allocator;
    var rig: Rig = .init();
    defer rig.deinit();

    try rig.add(&.{ .user = "useryy" });
    var track: Track = .{};
    const scene = rig.turn(&.{
        .work = .{ .box = work_box, .track = &track },
    });
    const painted = try projected(gpa, .{ .columns = 40, .rows = 24 }, &scene);
    defer gpa.free(painted);

    const user = std.mem.find(u8, painted, "useryy").?;
    const work = std.mem.find(u8, painted, "workbox").?;
    const activity = std.mem.find(u8, painted, "━").?;
    const footer = std.mem.find(u8, painted, "footerqq").?;
    try std.testing.expect(user < work);
    try std.testing.expect(work < activity);
    try std.testing.expect(activity < footer);
    try ui.testing.expectHides(painted, &.{"Working…"});
}

test "frame edge activity does not change the input tail height" {
    const gpa = std.testing.allocator;
    var rig: Rig = .init();
    defer rig.deinit();

    const prompt = rig.prompt(&.{});
    const turn = rig.turn(&.{});
    const prompt_painted = try projected(gpa, .{ .columns = 40, .rows = 24 }, &prompt);
    defer gpa.free(prompt_painted);
    const turn_painted = try projected(gpa, .{ .columns = 40, .rows = 24 }, &turn);
    defer gpa.free(turn_painted);

    try std.testing.expectEqual(
        ui.testing.paintedRows(prompt_painted),
        ui.testing.paintedRows(turn_painted),
    );
}

test "the prompt and turn tails show the editor caption above the editor" {
    const gpa = std.testing.allocator;
    var rig: Rig = .init();
    defer rig.deinit();
    try rig.editor.insert("draft text");

    try rig.add(&.{ .event = .{
        .text = "the turn failed",
        .severity = .failure,
    } });

    const scenes = [_][2]Scene{
        .{ rig.prompt(&.{ .caption = editor_caption }), rig.prompt(&.{}) },
        .{ rig.turn(&.{ .caption = editor_caption }), rig.turn(&.{}) },
    };
    for (&scenes) |*pair| {
        const painted = try projected(gpa, .{ .columns = 80, .rows = 24 }, &pair[0]);
        defer gpa.free(painted);

        const failure = std.mem.find(u8, painted, "the turn failed").?;
        const title = std.mem.find(u8, painted, "Sign in: anthropic-claude").?;
        const control = std.mem.find(u8, painted, "Enter: Replay callback URL").?;
        const draft = std.mem.find(u8, painted, "draft text").?;
        const footer = std.mem.find(u8, painted, "footerqq").?;
        try std.testing.expect(failure < title);
        try std.testing.expect(title < control);
        try std.testing.expect(control < draft);
        try std.testing.expect(draft < footer);

        const without = try projected(gpa, .{ .columns = 80, .rows = 24 }, &pair[1]);
        defer gpa.free(without);
        try ui.testing.expectHides(without, &.{"Sign in"});
        try std.testing.expectEqual(
            ui.testing.paintedRows(painted),
            ui.testing.paintedRows(without) + 1,
        );
    }
}

const editor_caption: ui.Caption = .{
    .title = "Sign in: anthropic-claude",
    .controls = "Enter: Replay callback URL · Esc: Cancel",
};

test "a narrow editor caption keeps every row inside the window in both tails" {
    const gpa = std.testing.allocator;
    var rig: Rig = .init();
    defer rig.deinit();

    const scenes = [_]Scene{
        rig.prompt(&.{ .caption = editor_caption }),
        rig.turn(&.{ .caption = editor_caption }),
    };
    for (&scenes) |*scene| {
        const painted = try projected(gpa, .{ .columns = 8, .rows = 24 }, scene);
        defer gpa.free(painted);
        const plain = try terminal.testing.plainText(gpa, painted);
        defer gpa.free(plain);
        var lines = std.mem.splitSequence(u8, plain, "\r\n");
        while (lines.next()) |row| {
            const line = std.mem.trimEnd(u8, row, "\r");
            try std.testing.expect(terminal.width.ofText(line) <= 8);
        }
        try ui.testing.expectShows(plain, &.{ui.paint.ellipsis});
    }
}

test "projection clips the oldest block to fill the window exactly" {
    const gpa = std.testing.allocator;
    var rig: Rig = .init();
    defer rig.deinit();

    var text = try ui.testing.numberedLines(gpa, 60);
    defer text.deinit(gpa);
    try rig.add(&.{ .model = text.items });

    const scene = rig.prompt(&.{});
    const rows: usize = 4;
    const painted = try projected(gpa, .{ .columns = 40, .rows = rows }, &scene);
    defer gpa.free(painted);

    try std.testing.expectEqual(
        rows * application.Settings.window_pages_default,
        ui.testing.paintedRows(painted),
    );
    try ui.testing.expectShows(painted, &.{"L59"});
    try ui.testing.expectHides(painted, &.{"L0"});
    try ui.testing.expectShows(painted, &.{"footerqq"});
}

test "a repeated projection composes the rows of the first one" {
    const gpa = std.testing.allocator;
    var rig: Rig = .init();
    defer rig.deinit();

    try rig.add(&.{ .user = "useryy" });
    try rig.add(&.{ .model = "## replyzz\n\nsome text" });

    const scene = rig.prompt(&.{});
    var screen: ui.testing.Rig = undefined;
    screen.init(gpa);
    defer screen.deinit();
    const size: terminal.View.Size = .{ .columns = 40, .rows = 24 };

    try project(gpa, &screen.view, size, &scene);
    const composed = screen.out.written().len;
    for (rig.transcript.block_list.items) |*block| {
        try std.testing.expectEqual(size.columns, block.cache.columns);
        try std.testing.expect(block.cache.lines.count() > 0);
    }

    try project(gpa, &screen.view, size, &scene);
    const replayed = screen.out.written()[composed..];
    try ui.testing.expectHides(replayed, &.{"useryy"});
    try ui.testing.expectHides(replayed, &.{"replyzz"});

    const streamed = screen.out.written().len;
    try rig.transcript.block_list.items[1].appendText(gpa, "\n\ngrownxx");
    try project(gpa, &screen.view, size, &scene);
    const grown = screen.out.written()[streamed..];
    try ui.testing.expectShows(grown, &.{"grownxx"});
    try ui.testing.expectHides(grown, &.{"useryy"});
}

test "a block outside the window releases the rows it retained" {
    const gpa = std.testing.allocator;
    var rig: Rig = .init();
    defer rig.deinit();

    try rig.addModels(0, 6);

    const tall = rig.prompt(&.{});
    gpa.free(try projected(gpa, .{ .columns = 40, .rows = 24 }, &tall));
    for (rig.transcript.block_list.items) |*block|
        try std.testing.expect(block.cache.lines.count() > 0);

    const short = rig.prompt(&.{ .window_pages = application.Settings.window_pages_min });
    const painted = try projected(gpa, .{ .columns = 40, .rows = 8 }, &short);
    defer gpa.free(painted);

    try ui.testing.expectHides(painted, &.{"block0"});
    const first = &rig.transcript.block_list.items[0];
    try std.testing.expectEqual(@as(usize, 0), first.cache.lines.count());
    try std.testing.expect(rig.transcript.block_list.lastPtr().?.cache.lines.count() > 0);
    for (rig.transcript.block_list.items, 0..) |*block, index| {
        var buffer: [16]u8 = undefined;
        const text = try std.mem.print(&buffer, "block{d}", .{index});
        if (std.mem.find(u8, painted, text) != null) continue;
        try std.testing.expectEqual(@as(usize, 0), block.cache.lines.count());
    }
}

fn resetSince(written: []const u8, painted: usize) bool {
    return std.mem.find(u8, written[painted..], terminal.escape.screen_reset) != null;
}

const StreamRig = struct {
    rig: Rig,
    screen: ui.testing.Rig,
    emulator: terminal.testing.Emulator,
    size: terminal.View.Size,

    fn init(self: *StreamRig, text: []const u8, options: *const struct {
        columns: usize = 40,
        rows: usize = 8,
        raw: bool = false,
        repaint: bool = false,
    }) !void {
        const gpa = std.testing.allocator;
        self.size = .{ .columns = options.columns, .rows = options.rows };
        self.rig = .init();
        errdefer self.rig.deinit();
        try self.rig.add(&.{ .model = text });
        _ = self.rig.transcript.present(.{ .verbose = true, .raw = options.raw });
        self.screen.init(gpa);
        errdefer self.screen.deinit();
        self.emulator = try .init(gpa, self.size.columns);
        errdefer self.emulator.deinit();
        self.emulator.resize(self.size.rows);
        try self.paint(options.repaint);
    }

    fn deinit(self: *StreamRig) void {
        self.emulator.deinit();
        self.screen.deinit();
        self.rig.deinit();
    }

    fn paint(self: *StreamRig, repaint: bool) !void {
        var scene = self.rig.prompt(&.{ .window_pages = 1 });
        scene.conversation.repaint = repaint;
        self.screen.out.clearRetainingCapacity();
        try project(std.testing.allocator, &self.screen.view, self.size, &scene);
        try self.emulator.feed(self.screen.out.written());
    }

    fn update(self: *StreamRig, chunks: []const []const u8, expected: enum { keep, reset }) !void {
        const block = self.rig.transcript.block_list.lastPtr().?;
        for (chunks) |chunk| try block.appendText(std.testing.allocator, chunk);
        try self.paint(false);
        const bytes = self.screen.out.written();
        const resets = std.mem.count(u8, bytes, terminal.escape.screen_reset);
        try std.testing.expectEqual(@as(usize, @intFromBool(expected == .reset)), resets);
        try std.testing.expectEqual(1, std.mem.count(u8, bytes, terminal.escape.sync_set));
        try std.testing.expectEqual(1, std.mem.count(u8, bytes, terminal.escape.sync_reset));
    }

    fn expectRow(self: *const StreamRig, index: usize, text: []const u8) !void {
        try std.testing.expect(index < self.emulator.document.items.len);
        try std.testing.expectEqualStrings(text, self.emulator.document.items[index].items);
    }
};

test "a streamed table keeps every row in scrollback across chunk boundaries" {
    const header = "\n| a | b |";
    const body = "\n| - | - |\n| c | d |";
    for ([_][]const []const u8{ &.{header ++ body}, &.{ header, body } }) |chunks| {
        var stream: StreamRig = undefined;
        try stream.init("Intro", &.{});
        defer stream.deinit();
        for (chunks) |chunk| try stream.update(&.{chunk}, .keep);
        const expected = [_][]const u8{
            "Intro",
            "┌───┬───┐",
            "│ a │ b │",
            "├───┼───┤",
            "│ c │ d │",
            "└───┴───┘",
        };
        for (expected, 0..) |row, index| try stream.expectRow(index, row);
    }
}

test "a single update can stream more rows than the retained window" {
    const gpa = std.testing.allocator;
    var stream: StreamRig = undefined;
    try stream.init("Intro", &.{});
    defer stream.deinit();
    var lines = try ui.testing.numberedLines(gpa, 30);
    defer lines.deinit(gpa);
    try stream.update(&.{ "\n", lines.items }, .keep);
    try stream.expectRow(0, "Intro");
    var expected = std.mem.splitScalar(u8, lines.items, '\n');
    var index: usize = 1;
    while (expected.next()) |row| : (index += 1) try stream.expectRow(index, row);
    try std.testing.expect(stream.emulator.cursor_visible);
}

test "new blocks outside the window reach scrollback before the retained rows" {
    var stream: StreamRig = undefined;
    try stream.init("Intro", &.{});
    defer stream.deinit();
    try stream.rig.addModels(0, 12);
    try stream.update(&.{}, .keep);
    try stream.expectRow(0, "Intro");
    for (0..12) |index| {
        var buffer: [16]u8 = undefined;
        const line = try std.mem.print(&buffer, "block{d}", .{index});
        try stream.expectRow(2 * index + 1, "");
        try stream.expectRow(2 * index + 2, line);
    }
}

test "a tail-only frame sends new blocks to scrollback without replaying unseen history" {
    var stream: StreamRig = undefined;
    try stream.init("unseen", &.{ .rows = 4 });
    defer stream.deinit();
    try ui.testing.expectHides(stream.screen.out.written(), &.{"unseen"});
    try stream.update(&.{}, .keep);
    try ui.testing.expectHides(stream.screen.out.written(), &.{"unseen"});
    try stream.rig.add(&.{ .model = "new reply" });
    try stream.update(&.{}, .keep);
    try ui.testing.expectHides(stream.screen.out.written(), &.{"unseen"});
    try stream.expectRow(1, "new reply");
    try stream.update(&.{}, .keep);
    try ui.testing.expectHides(stream.screen.out.written(), &.{"new reply"});
}

test "hidden thinking keeps the work row aligned after a full repaint" {
    const gpa = std.testing.allocator;
    var rig: Rig = .init();
    defer rig.deinit();
    try rig.add(&.{ .model = "Intro" });
    try rig.add(&.{ .thinking = "hidden" });
    _ = rig.transcript.present(.{ .verbose = false });
    var track: Track = .{};
    var scene = rig.turn(&.{ .window_pages = 1, .work = .{ .box = work_box, .track = &track } });
    const size: terminal.View.Size = .{ .columns = 40, .rows = 6 };
    var screen: ui.testing.Rig = undefined;
    screen.init(gpa);
    defer screen.deinit();
    scene.conversation.repaint = true;
    try project(gpa, &screen.view, size, &scene);
    scene.conversation.repaint = false;
    const painted = screen.out.written().len;
    try project(gpa, &screen.view, size, &scene);
    try std.testing.expect(!resetSince(screen.out.written(), painted));
    try rig.transcript.block_list.lastPtr().?.appendText(gpa, " more");
    try project(gpa, &screen.view, size, &scene);
    try std.testing.expect(!resetSince(screen.out.written(), painted));
}

test "a streamed raw continuation keeps its preceding row at the window boundary" {
    var stream: StreamRig = undefined;
    try stream.init("abcd", &.{ .columns = 4, .raw = true });
    defer stream.deinit();
    try stream.update(&.{"efghijklmnop"}, .keep);
    try stream.expectRow(0, "abcd");
    try stream.expectRow(1, "efgh");
    try std.testing.expect(stream.emulator.continued.items[1]);
}

test "a change of inline spans with identical output preserves table scrollback" {
    var stream: StreamRig = undefined;
    try stream.init("| a | b |\n| - | - |\n| abcdefgh | x\\", &.{ .columns = 11, .repaint = true });
    defer stream.deinit();
    try stream.update(&.{"\\"}, .keep);
    try stream.expectRow(3, "│ ab │ x\\ │");
}

test "a wider streamed table cell updates the border above the retained window" {
    var stream: StreamRig = undefined;
    try stream.init("Intro\n| A | B |\n| --- | --- |\n| a | b |", &.{ .rows = 11 });
    defer stream.deinit();
    try stream.expectRow(1, "┌───┬───┐");
    try stream.update(&.{"\n| ab | c |"}, .keep);
    try stream.expectRow(1, "┌────┬───┐");
    try std.testing.expectEqual(1, stream.emulator.screen_top);
    try stream.update(&.{ "\n| wider", " | c |" }, .keep);
    try stream.expectRow(1, "┌───────┬───┐");
    try std.testing.expectEqual(2, stream.emulator.screen_top);
    try stream.update(&.{"\n| widest | d |"}, .reset);
    try stream.expectRow(1, "┌────────┬───┐");
    try stream.update(&.{"\n| a | b |"}, .keep);
}

test "a streamed cell updates a wrapped row above the window without a column width change" {
    var stream: StreamRig = undefined;
    try stream.init("| a | b |\n| - | - |\n| abcde | x", &.{ .columns = 9, .repaint = true });
    defer stream.deinit();
    try stream.expectRow(4, "│ b │   │");
    try stream.update(&.{"yz"}, .reset);
    try stream.expectRow(4, "│ b │ y │");
    try stream.update(&.{"w |"}, .keep);
    try stream.expectRow(6, "│ d │ w │");
}

test "a streamed table delimiter keeps scrollback when the grid does not fit" {
    var stream: StreamRig = undefined;
    try stream.init("| a | b |", &.{ .columns = 8 });
    defer stream.deinit();
    try stream.update(&.{"\n| - | - |"}, .keep);
    try ui.testing.expectShows(stream.screen.out.written(), &.{"| - | -"});
}

test "a block rewrite above the window repaints the complete transcript" {
    const gpa = std.testing.allocator;
    var rig: Rig = .init();
    defer rig.deinit();
    const size: terminal.View.Size = .{ .columns = 40, .rows = 12 };

    try rig.add(&.{ .event = .{ .text = "waiting" } });
    try rig.add(&.{ .model = "block0" });

    var screen: ui.testing.Rig = undefined;
    screen.init(gpa);
    defer screen.deinit();
    const scene = rig.prompt(&.{ .window_pages = application.Settings.window_pages_min });
    try project(gpa, &screen.view, size, &scene);
    try ui.testing.expectShows(screen.out.written(), &.{"waiting"});

    try rig.addModels(1, 7);
    const slid = rig.prompt(&.{ .window_pages = application.Settings.window_pages_min });
    var painted = screen.out.written().len;
    try project(gpa, &screen.view, size, &slid);
    try ui.testing.expectShows(screen.out.written()[painted..], &.{"block6"});
    try ui.testing.expectHides(screen.out.written()[painted..], &.{"block0"});
    try std.testing.expect(!resetSince(screen.out.written(), painted));

    try rig.replace(0, &.{ .event = .{ .text = "changed above" } });
    painted = screen.out.written().len;
    try project(gpa, &screen.view, size, &slid);
    try std.testing.expect(resetSince(screen.out.written(), painted));
    painted = screen.out.written().len;
    try project(gpa, &screen.view, size, &slid);
    try std.testing.expect(!resetSince(screen.out.written(), painted));

    try rig.replace(0, &.{ .event = .{ .text = "changed again" } });
    painted = screen.out.written().len;
    try project(gpa, &screen.view, size, &slid);
    try std.testing.expect(resetSince(screen.out.written(), painted));
    try ui.testing.expectShows(screen.out.written()[painted..], &.{ "changed again", "block0" });

    var reply = try ui.testing.numberedLines(gpa, 20);
    defer reply.deinit(gpa);
    try rig.add(&.{ .model = reply.items });
    const streaming = rig.prompt(&.{ .window_pages = application.Settings.window_pages_min });
    try project(gpa, &screen.view, size, &streaming);
    for (0..4) |_| {
        try rig.transcript.block_list.lastPtr().?.appendText(gpa, "\nmore");
        painted = screen.out.written().len;
        try project(gpa, &screen.view, size, &streaming);
        try ui.testing.expectShows(screen.out.written()[painted..], &.{"more"});
        try std.testing.expect(!resetSince(screen.out.written(), painted));
    }

    var fresh_screen: ui.testing.Rig = undefined;
    fresh_screen.init(gpa);
    defer fresh_screen.deinit();
    var fresh_rig: Rig = .init();
    defer fresh_rig.deinit();
    try fresh_rig.add(&.{ .event = .{ .text = "unseen" } });
    for (rig.transcript.block_list.items[1..]) |*block| {
        const text = block.content.model.items;
        try fresh_rig.add(&.{ .model = text });
    }
    const hidden = fresh_rig.prompt(&.{ .window_pages = application.Settings.window_pages_min });
    try project(gpa, &fresh_screen.view, size, &hidden);
    try ui.testing.expectHides(fresh_screen.out.written(), &.{"unseen"});
    try fresh_rig.replace(0, &.{ .event = .{ .text = "changed unseen" } });
    painted = fresh_screen.out.written().len;
    try project(gpa, &fresh_screen.view, size, &hidden);
    try std.testing.expect(!resetSince(fresh_screen.out.written(), painted));
}

test "a work row rewrite above the window repaints the complete transcript" {
    const gpa = std.testing.allocator;
    var rig: Rig = .init();
    defer rig.deinit();

    var track: Track = .{};
    const scene = rig.turn(&.{
        .window_pages = application.Settings.window_pages_min,
        .work = .{ .box = work_box, .track = &track },
    });
    for ([_]struct { rows: usize, above: bool }{
        .{ .rows = 12, .above = false },
        .{ .rows = 4, .above = true },
    }) |case| {
        var screen: ui.testing.Rig = undefined;
        screen.init(gpa);
        defer screen.deinit();
        const size: terminal.View.Size = .{ .columns = 40, .rows = case.rows };
        track = .{ .epoch = screen.view.resetEpoch() };
        try project(gpa, &screen.view, size, &scene);
        try std.testing.expectEqual(
            case.above,
            std.mem.find(u8, screen.out.written(), "workbox") == null,
        );

        track.changed = true;
        var painted = screen.out.written().len;
        try project(gpa, &screen.view, size, &scene);
        try std.testing.expectEqual(case.above, resetSince(screen.out.written(), painted));
        track.changed = false;
        for (0..3) |_| {
            painted = screen.out.written().len;
            try project(gpa, &screen.view, size, &scene);
            try std.testing.expect(!resetSince(screen.out.written(), painted));
        }

        track = .{ .changed = true };
        painted = screen.out.written().len;
        try project(gpa, &screen.view, size, &scene);
        try std.testing.expect(!resetSince(screen.out.written(), painted));
    }
}

test "the retained window follows the configured page count" {
    const gpa = std.testing.allocator;
    var rig: Rig = .init();
    defer rig.deinit();

    var text = try ui.testing.numberedLines(gpa, 200);
    defer text.deinit(gpa);
    try rig.add(&.{ .model = text.items });

    const rows: usize = 4;
    for ([_]usize{ application.Settings.window_pages_min, 3, 12 }) |pages| {
        const scene = rig.prompt(&.{ .window_pages = pages });
        const painted = try projected(gpa, .{ .columns = 40, .rows = rows }, &scene);
        defer gpa.free(painted);
        try std.testing.expectEqual(rows * pages, ui.testing.paintedRows(painted));
    }
}
