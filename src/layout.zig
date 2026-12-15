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
        transcript: []ui.Block,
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
        activity: ui.paint.Activity,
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
};

const EditorPresentation = struct {
    editor: *const ui.Editor,
    activity: ?ui.paint.Activity,
    caption: ?ui.Caption,
    extra_rows: usize = 0,

    fn rows(self: *const EditorPresentation, size: terminal.View.Size) usize {
        const caption_rows = if (self.caption) |caption| caption.rows(size.columns) else 0;
        return caption_rows + self.editor.rows(size, editorRows(size.rows -| self.extra_rows));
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
        }, editorRows(viewport_rows -| self.extra_rows));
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
                try work.details.render(placement);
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

const Slot = struct { component: Component, id: usize, leading_blank: bool };

pub fn pickerRows(viewport_rows: usize) usize {
    return @max(viewport_rows -| status_rows, 1);
}

pub fn extraRows(work: ?Work, caption: ?ui.Caption, columns: usize) usize {
    const details = if (work) |value| value.details.count else 0;
    return details + if (caption) |value| value.rows(columns) else 0;
}

pub fn editorRows(viewport_rows: usize) usize {
    const gap_rows = 1;
    const work_rows = 1;
    const transcript_rows_shown = 1;
    return viewport_rows -|
        (status_rows + gap_rows + work_rows + gap_rows + transcript_rows_shown);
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
    const status_shown = scene.tail != .picking or size.rows > status_rows or
        scene.status.notice != null;
    const total = scene.transcript.len + tailCount(&scene.tail) + @intFromBool(status_shown);
    const capacity = size.rows * scene.window_pages;

    var rows: usize = 0;
    var shown: usize = 0;
    while (shown < total and (scene.repaint or rows < capacity)) : (shown += 1) {
        const slot = slotAt(scene, .{ .index = total - 1 - shown, .columns = size.columns });
        rows += @intFromBool(slot.leading_blank) + slot.component.measure(size);
    }
    var skip = if (!scene.repaint and rows > capacity) rows - capacity else 0;
    var start = total - shown;
    var repaint = scene.repaint;
    const epoch = view.resetEpoch();
    for (0..start) |index| if (slotRewritten(scene, index, epoch)) {
        repaint = true;
    };
    if (skip > 0 and slotRewritten(scene, start, epoch)) {
        const first = slotAt(scene, .{ .index = start, .columns = size.columns });
        if (skip > @intFromBool(first.leading_blank)) repaint = true;
    }
    var measured_all = scene.repaint;
    for (0..2) |_| {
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
        for (scene.transcript[0..@min(start, scene.transcript.len)]) |*block| block.release(gpa);

        const sink = if (repaint)
            try view.beginRepaint(size, .{ .pages = scene.window_pages, .rows = rows })
        else
            try view.beginFrame(size, scene.window_pages);
        var index = start;
        while (index < total) : (index += 1) {
            const slot = slotAt(scene, .{ .index = index, .columns = size.columns });
            const placement: ui.paint.Placement = .{
                .sink = sink,
                .id = slot.id,
                .columns = size.columns,
                .base = @intFromBool(slot.leading_blank),
                .skip = if (index == start) skip else 0,
            };
            if (slot.leading_blank and placement.skip == 0) {
                sink.begin();
                sink.end(.{ .id = slot.id, .line = 0 });
            }
            try slot.component.render(gpa, &placement, size.rows);
        }
        if (!repaint and view.repaintRequired()) {
            repaint = true;
            continue;
        }
        try view.render();
        for (start..total) |slot_index| stampSlot(scene, slot_index, view.resetEpoch());
        return;
    }
    unreachable;
}

fn slotRewritten(scene: *const Scene.Conversation, index: usize, epoch: u64) bool {
    if (index < scene.transcript.len) return scene.transcript[index].takeRewritten(epoch);
    const work = workAt(&scene.tail, index - scene.transcript.len) orelse return false;
    return work.track.changed and work.track.epoch == epoch;
}

fn stampSlot(scene: *const Scene.Conversation, index: usize, epoch: u64) void {
    if (index < scene.transcript.len) return scene.transcript[index].stampEpoch(epoch);
    const work = workAt(&scene.tail, index - scene.transcript.len) orelse return;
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
    if (index < scene.transcript.len) return .{
        .component = .{ .block = &scene.transcript[index] },
        .id = index,
        .leading_blank = index > 0 and scene.transcript[index].rows(options.columns) > 0,
    };
    const offset = index - scene.transcript.len;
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
            .transcript = self.transcript.block_list.items,
            .tail = .{ .prompt = .{ .caption = options.caption, .editor = &self.editor } },
            .status = &test_status,
        } };
    }

    fn turn(self: *Rig, options: *const TurnOptions) Scene {
        return .{ .conversation = .{
            .window_pages = options.window_pages,
            .transcript = self.transcript.block_list.items,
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
    .title = .{ .text = "Sign in: anthropic-claude" },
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
