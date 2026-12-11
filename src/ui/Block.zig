const std = @import("std");
const application = @import("application");
const format = @import("../format.zig");

const core = @import("core");
const terminal = @import("terminal");
const agent = @import("agent.zig");
const Caption = @import("Caption.zig");
const gauge = @import("gauge.zig");
const markdown = @import("markdown.zig");
const Message = @import("Message.zig");
const paint = @import("paint.zig");
const role = @import("role.zig");
const testing = @import("testing.zig");

const Block = @This();

content: Content,
record_id: ?u64 = null,
cache: Cache = .{},
mode: Mode = .{ .verbose = true },
work: ?Work = null,

pub const Mode = struct { verbose: bool, raw: bool = false };

pub const Work = struct {
    started_ms: i64,
    end: ?End = null,
    hidden: bool = false,
    summary: Row = .{},

    const identity_prefix = "Work: ";
    const description_marker = ": ";

    pub const End = struct {
        time_ms: i64,
        status: application.Record.Work.Status,
    };

    pub const Summary = struct {
        elapsed_ms: i64,
        state: State,

        pub const State = union(enum) {
            open: Open,
            parallel: Parallel,
            closed: Closed,
        };

        pub const Open = struct {
            actor: Actor,
            phase: application.ToolProgress.Phase,

            pub const Actor = union(enum) {
                agent,
                subagent: Subagent,
            };

            pub const Subagent = struct {
                agent: application.ToolAgent,
                context: ?application.ToolProgress.Context,
            };
        };

        const Parallel = struct {
            count: usize = 0,
            phases: std.enums.EnumArray(Phase, usize) = .initFill(0),

            const Phase = std.meta.Tag(application.ToolProgress.Phase);

            fn write(self: *const Parallel, writer: *std.Io.Writer) std.Io.Writer.Error!void {
                for (std.enums.values(Phase)) |phase| {
                    const count = self.phases.get(phase);
                    if (count == 0) continue;
                    const label = switch (phase) {
                        .starting => "Starting",
                        .waiting => "Waiting",
                        .thinking => "Thinking",
                        .writing => "Writing text",
                        .retrying => "Retrying",
                        .calling => "Calling tools",
                        .running => "Running tools",
                    };
                    try writer.print("{s}{s}: {d}", .{ paint.separator, label, count });
                }
            }
        };

        pub const Closed = struct {
            status: application.Record.Work.Status,
            tool_call_count: usize,
        };

        pub fn active(live: *const application.Live, names: [][]const u8) State {
            var parallel: Parallel = .{};
            var single: ?*const application.ToolProgress.Subagent = null;
            for (live.calls) |*call| {
                const running = switch (call.phase) {
                    .pending => continue,
                    .running => |*running| running,
                };
                const progress = if (running.progress) |*progress| progress else continue;
                switch (progress.*) {
                    .bash => {},
                    .subagent => |*subagent| {
                        single = subagent;
                        parallel.count += 1;
                        parallel.phases.getPtr(std.meta.activeTag(subagent.phase)).* += 1;
                    },
                }
            }
            if (parallel.count > 1) return .{ .parallel = parallel };
            if (single) |subagent| return .{ .open = .{
                .actor = .{ .subagent = .{ .agent = subagent.agent, .context = subagent.context } },
                .phase = subagent.phase,
            } };
            return .{ .open = .{ .actor = .agent, .phase = live.activity(names) orelse .waiting } };
        }

        pub fn write(
            self: *const Summary,
            writer: *std.Io.Writer,
            layout: *Layout,
        ) std.Io.Writer.Error!void {
            var maybe_detail: ?paint.Metadata.Identity.Detail = null;
            switch (self.state) {
                .open => |*open| {
                    try writer.print("{s}{t} ", .{ identity_prefix, open.actor });
                    maybe_detail = try writeActivity(writer, &open.phase);
                },
                .parallel => |*parallel| try writer.print("{s}{d} subagents", .{
                    identity_prefix, parallel.count,
                }),
                .closed => |*closed| {
                    try writer.print("{s}{t}", .{ identity_prefix, closed.status });
                },
            }
            layout.* = .{ .identity_end = writer.buffered().len, .detail = maybe_detail };
            var time_buffer: [24]u8 = undefined;
            const time = format.durationSeconds(&time_buffer, self.elapsed_ms);
            try writer.print("{s}Time: {s}", .{ paint.separator, time });
            layout.appendField(.{ .end = writer.buffered().len });
            switch (self.state) {
                .open => |*open| switch (open.actor) {
                    .agent => {},
                    .subagent => |*subagent| {
                        if (subagent.context) |context| {
                            try writer.writeAll(paint.separator);
                            const accent = try gauge.writeContext(writer, &.{
                                .context = context,
                                .form = .short,
                            });
                            layout.appendField(.{ .end = writer.buffered().len, .accent = accent });
                        }
                        const fields = try agent.write(writer, &subagent.agent);
                        for (fields) |field| layout.appendField(field);
                        if (layout.detail) |*detail| detail.fields_outranked = fields.len;
                    },
                },
                .parallel => |*parallel| {
                    try parallel.write(writer);
                    layout.appendField(.{ .end = writer.buffered().len });
                },
                .closed => |*closed| {
                    try writer.print(
                        "{s}Tool calls: {d}",
                        .{ paint.separator, closed.tool_call_count },
                    );
                    layout.appendField(.{ .end = writer.buffered().len });
                },
            }
        }

        fn writeActivity(
            writer: *std.Io.Writer,
            phase: *const application.ToolProgress.Phase,
        ) std.Io.Writer.Error!?paint.Metadata.Identity.Detail {
            try writer.writeAll(switch (phase.*) {
                .starting => "starts",
                .waiting => "waits for the model",
                .thinking => "thinks",
                .writing => "writes text",
                .retrying => "retries the request",
                .calling => "calls",
                .running => "runs",
            });
            const tools = switch (phase.*) {
                .starting, .waiting, .thinking, .writing, .retrying => return null,
                .calling => |names| {
                    try writeNames(writer, names);
                    return null;
                },
                .running => |*tools| tools,
            };
            try writeNames(writer, tools.names);
            const command = tools.command orelse return null;
            const start = writer.buffered().len;
            try writer.writeAll(description_marker);
            const emphasis_start = writer.buffered().len;
            try format.writeSingleLine(writer, command.description);
            if (writer.buffered().len == emphasis_start) {
                writer.undo(description_marker.len);
                return null;
            }
            return .{
                .start = start,
                .emphasis_start = emphasis_start,
                .end = writer.buffered().len,
            };
        }

        fn writeNames(writer: *std.Io.Writer, names: []const []const u8) std.Io.Writer.Error!void {
            for (names, 0..) |name, index| {
                try writer.writeAll(if (index == 0) " " else ", ");
                try format.writeSingleLine(writer, name);
            }
        }

        fn status(self: *const Summary) ?application.Record.Work.Status {
            return switch (self.state) {
                .open, .parallel => null,
                .closed => |*closed| closed.status,
            };
        }

        pub fn row(self: *const Summary) Row {
            var result: Row = .{ .status = self.status() };
            var writer: std.Io.Writer = .fixed(&result.buffer);
            self.write(&writer, &result.layout) catch unreachable;
            result.length = writer.buffered().len;
            return result;
        }
    };

    pub const Layout = struct {
        identity_end: usize = 0,
        detail: ?paint.Metadata.Identity.Detail = null,
        field_buffer: [4]paint.Metadata.Field = @splat(.{ .end = 0 }),
        field_count: usize = 0,

        fn appendField(self: *Layout, field: paint.Metadata.Field) void {
            self.field_buffer[self.field_count] = field;
            self.field_count += 1;
        }

        fn fields(self: *const Layout) []const paint.Metadata.Field {
            return self.field_buffer[0..self.field_count];
        }
    };

    pub const Row = struct {
        buffer: [128]u8 = undefined,
        length: usize = 0,
        layout: Layout = .{},
        status: ?application.Record.Work.Status = null,

        fn text(self: *const Row) []const u8 {
            return self.buffer[0..self.length];
        }

        pub fn box(self: *const Row) paint.Box {
            return Work.box(self.text(), &self.layout, self.status);
        }
    };

    pub fn box(
        text: []const u8,
        layout: *const Layout,
        maybe_status: ?application.Record.Work.Status,
    ) paint.Box {
        return .{
            .text = text,
            .metadata = .{
                .identity = .{
                    .end = layout.identity_end,
                    .value = .{ .start = identity_prefix.len, .end = layout.identity_end },
                    .detail = layout.detail,
                    .role = if (maybe_status) |status| switch (status) {
                        .complete => .success,
                        .canceled, .truncated => .warning,
                        .failed => .@"error",
                    } else .activity,
                },
                .fields = layout.fields(),
            },
        };
    }
};

const Content = union(enum) {
    intro: std.ArrayList(u8),
    user: std.ArrayList(u8),
    user_note: UserNote,
    thinking: std.ArrayList(u8),
    model: std.ArrayList(u8),
    tool_result: ToolResult,
    event: Event,
};

pub const Kind = std.meta.Tag(Content);

pub const Source = union(Kind) {
    intro: []const u8,
    user: []const u8,
    user_note: Note,
    thinking: []const u8,
    model: []const u8,
    tool_result: ToolResult.Payload,
    event: Event.Payload,
};

pub const Note = struct {
    text: []const u8,
    metadata: ?paint.Metadata = null,
};

const UserNote = struct {
    text: std.ArrayList(u8),
    metadata: ?paint.Metadata,
};

const ToolResult = struct {
    text: std.ArrayList(u8),
    raw: paint.Raw,
    metadata: paint.Metadata,
    input: ?paint.Box.Input,

    const Payload = struct {
        text: []const u8,
        call: Call,
        metadata: paint.Metadata,
        input: ?paint.Box.Input = null,
        started_ms: i64 = 0,

        const Call = struct { name: []const u8, arguments: []const u8 };
    };

    fn composeRaw(gpa: std.mem.Allocator, payload: *const Payload) !paint.Raw {
        const text = payload.text;
        const head_end = std.mem.findScalar(u8, text, '\n') orelse text.len;
        const input_lines: paint.Box.Range = if (payload.input) |input| .{
            .start = input.start - 1,
            .end = input.end,
        } else .{ .start = text.len, .end = text.len };
        std.debug.assert(input_lines.start >= head_end);
        const call = &payload.call;
        const raw_text = try std.mem.concat(gpa, u8, &.{
            text[0..head_end],
            "\n",
            call.name,
            " ",
            call.arguments,
            text[head_end..input_lines.start],
            text[input_lines.end..],
        });
        errdefer gpa.free(raw_text);
        var marks = try paint.metadataMarks(gpa, &payload.metadata);
        errdefer marks.deinit(gpa);
        const call_start = head_end + "\n".len;
        try marks.append(gpa, .{
            .start = call_start,
            .end = call_start + call.name.len + " ".len + call.arguments.len,
            .role = .accent,
        });
        return .{ .text = raw_text, .role = .muted, .marks = try marks.toOwnedSlice(gpa) };
    }

    fn eql(self: *const ToolResult, other: *const ToolResult) bool {
        return std.mem.eql(u8, self.text.items, other.text.items) and
            std.mem.eql(u8, self.raw.text, other.raw.text);
    }
};

pub const Event = struct {
    text: std.ArrayList(u8),
    severity: Message.Severity,
    link: ?paint.Box.Range,

    pub const Payload = struct {
        text: []const u8,
        severity: Message.Severity = .information,
        link: ?paint.Box.Range = null,
    };

    fn init(gpa: std.mem.Allocator, payload: *const Payload) !Event {
        return .{
            .text = try copy(gpa, payload.text),
            .severity = payload.severity,
            .link = payload.link,
        };
    }
};

const Look = union(enum) {
    caption: Caption,
    box: struct { role: role.Name, body: paint.Box },
    notice: struct { style: paint.NoticeStyle, text: []const u8 },
    markdown: struct { role: ?role.Name, text: []const u8 },
    raw: paint.Raw,
};

const Cache = struct {
    columns: usize = 0,
    lines: terminal.View.Lines = .empty,
    epoch: ?u64 = null,
    rewritten: bool = false,

    fn deinit(self: *Cache, gpa: std.mem.Allocator) void {
        self.lines.deinit(gpa);
    }

    fn retained(self: *const Cache, columns: usize) ?*const terminal.View.Lines {
        if (self.columns != columns or self.lines.count() == 0) return null;
        return &self.lines;
    }

    fn retain(
        self: *Cache,
        gpa: std.mem.Allocator,
        sink: *const terminal.View.Sink,
        options: struct { columns: usize, first_row: usize },
    ) !void {
        self.columns = options.columns;
        self.lines.clearRetainingCapacity();
        try sink.capture(gpa, options.first_row, &self.lines);
    }

    fn forget(self: *Cache) void {
        self.lines.clearRetainingCapacity();
    }

    fn invalidate(self: *Cache) void {
        self.forget();
        self.rewritten = true;
    }
};

pub fn init(gpa: std.mem.Allocator, source: *const Source) !Block {
    return .{
        .work = switch (source.*) {
            .thinking => .{ .started_ms = 0 },
            .tool_result => |*result| .{ .started_ms = result.started_ms },
            .intro, .user, .user_note, .model, .event => null,
        },
        .content = switch (source.*) {
            .tool_result => |*result| tool_result: {
                const metadata = try copyMetadata(gpa, &result.metadata);
                errdefer gpa.free(metadata.fields);
                const raw = try ToolResult.composeRaw(gpa, result);
                errdefer {
                    gpa.free(raw.text);
                    gpa.free(raw.marks);
                }
                break :tool_result .{ .tool_result = .{
                    .text = try copy(gpa, result.text),
                    .raw = raw,
                    .metadata = metadata,
                    .input = result.input,
                } };
            },
            .user_note => |*note| user_note: {
                const maybe_metadata = if (note.metadata) |*metadata|
                    try copyMetadata(gpa, metadata)
                else
                    null;
                errdefer if (maybe_metadata) |metadata| gpa.free(metadata.fields);
                break :user_note .{ .user_note = .{
                    .text = try copy(gpa, note.text),
                    .metadata = maybe_metadata,
                } };
            },
            .event => |*event| .{ .event = try Event.init(gpa, event) },
            inline else => |text, tag| @unionInit(Content, @tagName(tag), try copy(gpa, text)),
        },
    };
}

fn copy(gpa: std.mem.Allocator, text: []const u8) !std.ArrayList(u8) {
    var list: std.ArrayList(u8) = .empty;
    try list.appendSlice(gpa, text);
    return list;
}

fn copyMetadata(gpa: std.mem.Allocator, metadata: *const paint.Metadata) !paint.Metadata {
    return .{
        .identity = metadata.identity,
        .fields = try gpa.dupe(paint.Metadata.Field, metadata.fields),
    };
}

pub fn deinit(self: *Block, gpa: std.mem.Allocator) void {
    switch (self.content) {
        .intro, .user, .thinking, .model => |*text| text.deinit(gpa),
        .user_note => |*note| {
            note.text.deinit(gpa);
            if (note.metadata) |metadata| gpa.free(metadata.fields);
        },
        .tool_result => |*result| {
            result.text.deinit(gpa);
            gpa.free(result.raw.text);
            gpa.free(result.raw.marks);
            gpa.free(result.metadata.fields);
        },
        .event => |*event| event.text.deinit(gpa),
    }
    self.cache.deinit(gpa);
}

pub fn appendText(self: *Block, gpa: std.mem.Allocator, delta: []const u8) !void {
    switch (self.content) {
        .thinking, .model => |*list| try list.appendSlice(gpa, delta),
        .intro, .user, .user_note, .tool_result, .event => unreachable,
    }
    self.cache.forget();
}

pub fn sameContent(self: *const Block, other: *const Block) bool {
    if (std.meta.activeTag(self.content) != std.meta.activeTag(other.content)) return false;
    return switch (self.content) {
        .tool_result => |*result| result.eql(&other.content.tool_result),
        .user_note => |*note| std.mem.eql(
            u8,
            note.text.items,
            other.content.user_note.text.items,
        ),
        .event => |*event| event.severity == other.content.event.severity and
            std.meta.eql(event.link, other.content.event.link) and
            std.mem.eql(u8, event.text.items, other.content.event.text.items),
        inline else => |list, tag| std.mem.eql(
            u8,
            list.items,
            @field(other.content, @tagName(tag)).items,
        ),
    };
}

pub fn adoptCache(self: *Block, previous: *const Block) void {
    self.cache.epoch = previous.cache.epoch;
    self.cache.rewritten = true;
}

pub fn release(self: *Block, gpa: std.mem.Allocator) void {
    self.cache.lines.clear(gpa);
}

pub fn takeRewritten(self: *Block, epoch: u64) bool {
    defer self.cache.rewritten = false;
    return self.cache.rewritten and self.cache.epoch == epoch;
}

pub fn stampEpoch(self: *Block, epoch: u64) void {
    self.cache.epoch = epoch;
}

pub fn present(self: *Block, mode: Mode) void {
    if (std.meta.eql(self.mode, mode)) return;
    self.mode = mode;
    self.cache.forget();
}

pub fn presentWork(self: *Block, maybe_summary: ?*const Work.Summary) void {
    const work = &self.work.?;
    const hidden = maybe_summary == null;
    if (hidden != work.hidden) self.cache.invalidate();
    work.hidden = hidden;
    const summary = maybe_summary orelse return;
    const row = summary.row();
    if (std.mem.eql(u8, work.summary.text(), row.text())) return;
    work.summary = row;
    self.cache.invalidate();
}

fn look(self: *const Block) Look {
    if (!self.mode.verbose) {
        if (self.work) |*work| return .{ .box = .{
            .role = .text,
            .body = work.summary.box(),
        } };
    }
    if (self.mode.raw) switch (self.content) {
        .user => |list| return .{ .raw = .{ .text = list.items, .role = .user_text } },
        .model => |list| return .{ .raw = .{ .text = trimBlank(list.items) } },
        .thinking => |list| return .{ .raw = .{
            .text = trimBlank(list.items),
            .role = .muted,
            .italic = true,
        } },
        .tool_result => |*result| return .{ .raw = result.raw },
        .intro, .user_note, .event => {},
    };
    return switch (self.content) {
        .intro => |list| .{ .caption = .{
            .title = "Drinky",
            .controls = list.items,
            .rows_max = 1,
        } },
        .user => |list| .{ .box = .{
            .role = .user,
            .body = .{ .text = list.items, .padded = true },
        } },
        .user_note => |*note| .{ .notice = .{
            .style = .{
                .role = paint.NoticeStyle.note.role,
                .prefix = paint.NoticeStyle.note.prefix,
                .fit = .{ .head = note.metadata },
            },
            .text = note.text.items,
        } },
        .thinking => |list| .{ .markdown = .{ .role = .muted, .text = trimBlank(list.items) } },
        .model => |list| .{ .markdown = .{ .role = null, .text = trimBlank(list.items) } },
        .tool_result => |*result| .{ .box = .{
            .role = .text,
            .body = .{
                .text = result.text.items,
                .metadata = result.metadata,
                .input = result.input,
            },
        } },
        .event => |*event| event: {
            var style: paint.NoticeStyle = .of(event.severity);
            style.fit = .{ .wrap = .{ .link = event.link } };
            break :event .{ .notice = .{ .style = style, .text = event.text.items } };
        },
    };
}

fn isHidden(self: *const Block) bool {
    if (!self.mode.verbose) return if (self.work) |*work| work.hidden else false;
    return self.content == .thinking and paint.isBlank(self.content.thinking.items);
}

pub fn rows(self: *const Block, columns: usize) usize {
    if (self.isHidden()) return 0;
    if (self.cache.retained(columns)) |lines| return lines.count();
    return switch (self.look()) {
        .caption => |caption| caption.rows(columns),
        .box => |*shown| paint.boxRows(&shown.body, columns),
        .notice => |*shown| paint.noticeRows(&shown.style, shown.text, columns),
        .markdown => |shown| markdown.rows(shown.text, columns),
        .raw => |*shown| shown.rows(columns),
    };
}

pub fn render(
    self: *Block,
    gpa: std.mem.Allocator,
    placement: *const paint.Placement,
) !void {
    if (self.isHidden()) {
        self.cache.rewritten = false;
        return;
    }
    if (self.cache.retained(placement.columns)) |lines| return replay(placement, lines);
    const first_row = placement.sink.composed();
    switch (self.look()) {
        .caption => |caption| _ = try caption.render(placement),
        .box => |*shown| try paint.box(placement, shown.role, &shown.body),
        .notice => |*shown| try paint.notice(placement, &shown.style, shown.text),
        .markdown => |shown| try markdown.render(placement, shown.role, shown.text),
        .raw => |*shown| try shown.render(placement),
    }
    self.cache.rewritten = false;
    if (placement.skip > 0) return;
    try self.cache.retain(gpa, placement.sink, .{
        .columns = placement.columns,
        .first_row = first_row,
    });
}

fn replay(placement: *const paint.Placement, lines: *const terminal.View.Lines) !void {
    for (0..lines.count()) |index| {
        const line = placement.base + index;
        if (!placement.begin(line)) continue;
        try placement.sink.replay(lines, index);
        placement.end(line);
    }
}

fn trimBlank(text: []const u8) []const u8 {
    const first = std.mem.findNone(u8, text, application.reference.blank_bytes) orelse
        return text[0..0];
    const line_start = if (std.mem.findScalarLast(u8, text[0..first], '\n')) |newline|
        newline + 1
    else
        0;
    return std.mem.trimEnd(u8, text[line_start..], application.reference.blank_bytes);
}

test "each block variant renders exactly the rows it counts" {
    const gpa = std.testing.allocator;
    const bash_identity = "Tool: bash (complete)";
    const bash_head = bash_identity ++ " · Exit code: 1";
    const bash_command = "ls -la\n  long-argument";
    const cases = [_]Block.Source{
        .{ .intro = "a single intro line" },
        .{ .event = .{ .text = "first\nsecond\nthird" } },
        .{ .event = .{ .text = "boom", .severity = .failure } },
        .{ .user = "a user message long enough to wrap across the narrow test width more " ++
            "than once" },
        .{ .user_note = .{
            .text = "Skill: zig-style · File: .agents/skills/zig-style/SKILL.md",
        } },
        .{ .model = "model reply\nwith a blank\n\nthen a long paragraph that must wrap " ++
            "several rows" },
        .{ .thinking = "reasoning that runs on\n\nlong enough to wrap across the narrow " ++
            "test width more than once" },
        .{ .model = markdown_reply },
        .{ .thinking = markdown_reply },
        .{ .tool_result = .{
            .text = "Tool: read (failed)\nError: Drinky could not read foo.zig.",
            .call = .{ .name = "read", .arguments = "{}" },
            .metadata = .{ .identity = .{ .end = "Tool: read (failed)".len, .role = .@"error" } },
        } },
        .{ .tool_result = .{
            .text = bash_head ++ "\n" ++ bash_command,
            .call = .{ .name = "bash", .arguments = "{}" },
            .metadata = .{
                .identity = .{ .end = bash_identity.len, .role = .success },
                .fields = &.{.{ .end = bash_head.len }},
            },
            .input = .{
                .start = bash_head.len + 1,
                .end = bash_head.len + 1 + bash_command.len,
            },
        } },
        .{ .tool_result = .{
            .text = "Tool: describe_drinky",
            .call = .{ .name = "describe_drinky", .arguments = "{}" },
            .metadata = .{ .identity = .{ .end = "Tool: describe_drinky".len } },
        } },
        .{ .user = "你好世界" },
    };
    const widths = [_]usize{ 16, 3, 2 };
    for (&cases) |*case| {
        var block = try Block.init(gpa, case);
        defer block.deinit(gpa);
        for (widths) |columns| {
            const counted = block.rows(columns);
            try std.testing.expectEqual(counted, try renderedRows(gpa, &block, columns, 0));
        }
    }
}

test "a raw block renders the rows it counts" {
    const gpa = std.testing.allocator;
    const cases = [_]Block.Source{
        .{ .user = "a\tprompt long enough to wrap\n\n你好世界" },
        .{ .model = "**reply** long enough to wrap\n- item" },
        .{ .thinking = "e\u{0301}\u{FE0F}x\u{200B}y" },
        failed_command.source,
    };
    for (&cases) |*case| {
        var block = try Block.init(gpa, case);
        defer block.deinit(gpa);
        block.present(.{ .verbose = true, .raw = true });
        for ([_]usize{ 16, 3, 2, 1 }) |columns| {
            const counted = block.rows(columns);
            try std.testing.expectEqual(counted, try composedRows(gpa, &block, columns));
        }
    }
}

test "a raw tool block keeps its whole status line, its call, and its error, but no input" {
    const gpa = std.testing.allocator;
    var block = try Block.init(gpa, &failed_command.source);
    defer block.deinit(gpa);
    block.present(.{ .verbose = true, .raw = true });
    try std.testing.expectEqual(@as(usize, 3), block.rows(80));
    for ([_]usize{ 80, 12 }) |columns| {
        const painted = try rendered(gpa, &block, columns, 0);
        defer gpa.free(painted);
        const plain = try terminal.testing.plainText(gpa, painted);
        defer gpa.free(plain);
        const lines = failed_command.head ++ "\r\nbash " ++ failed_command.arguments ++ "\r\n" ++
            failed_command.detail;
        try std.testing.expect(std.mem.find(u8, plain, lines) != null);
    }
    const painted = try rendered(gpa, &block, 80, 0);
    defer gpa.free(painted);
    const dim = "\x1b[2m";
    try testing.expectShows(painted, comptime &.{
        role.sequence(.muted) ++ role.sequence(.@"error") ++ dim ++ failed_command.identity,
        role.sequence(.warning) ++ dim ++ "time limit",
        role.sequence(.accent) ++ "bash {",
        role.sequence(.muted) ++ failed_command.detail,
    });
}

test "a tool block releases each partial allocation" {
    try std.testing.checkAllAllocationFailures(
        core.testing.no_resize_allocator,
        checkToolAllocations,
        .{},
    );
}

fn checkToolAllocations(gpa: std.mem.Allocator) !void {
    var block = try Block.init(gpa, &failed_command.source);
    block.deinit(gpa);
}

const failed_command = struct {
    const identity = "Tool: bash (failed)";
    const exit_code = paint.separator ++ "Exit code: 1";
    const head = identity ++ exit_code ++ paint.separator ++ "Stopped: time limit";
    const command = "ls -la\n  next";
    const detail = "Error: Drinky could not run the command.";
    const arguments = "{\"command\":\"ls -la\\n  next\"}";
    const source: Block.Source = .{ .tool_result = .{
        .text = head ++ "\n" ++ command ++ "\n" ++ detail,
        .call = .{ .name = "bash", .arguments = arguments },
        .metadata = .{
            .identity = .{ .end = identity.len, .role = .@"error" },
            .fields = &.{
                .{ .end = identity.len + exit_code.len },
                .{
                    .end = head.len,
                    .accent = .{ .start = head.len - "time limit".len, .role = .warning },
                },
            },
        },
        .input = .{ .start = head.len + 1, .end = head.len + 1 + command.len },
    } };
};

test "a render cache returns every allocation failure and releases each partial allocation" {
    try std.testing.checkAllAllocationFailures(
        core.testing.no_resize_allocator,
        checkRenderAllocations,
        .{},
    );
}

fn checkRenderAllocations(gpa: std.mem.Allocator) !void {
    var block = try Block.init(gpa, &.{ .model = "Answer." });
    defer block.deinit(gpa);
    var rig: testing.Rig = undefined;
    rig.init(std.testing.allocator);
    defer rig.deinit();
    const placement = try rig.begin(&.{ .columns = 80, .rows = 24 });
    try block.render(gpa, &placement);
    try testing.expectShows(try rig.painted(), &.{"Answer."});
}

const markdown_reply =
    \\## Findings
    \\- one bullet with words enough to wrap
    \\  - a nested bullet
    \\
    \\> quoted
    \\
    \\```zig
    \\const answer = 42;
    \\```
    \\
    \\That is **it**.
;

fn rendered(gpa: std.mem.Allocator, block: *Block, columns: usize, skip: usize) ![]u8 {
    var rig: testing.Rig = undefined;
    rig.init(gpa);
    defer rig.deinit();
    const placement = try rig.begin(&.{
        .columns = columns,
        .rows = 100,
        .pages = 8,
        .skip = skip,
    });
    try block.render(gpa, &placement);
    return gpa.dupe(u8, try rig.painted());
}

fn composedRows(gpa: std.mem.Allocator, block: *Block, columns: usize) !usize {
    var rig: testing.Rig = undefined;
    rig.init(gpa);
    defer rig.deinit();
    const placement = try rig.begin(&.{ .columns = columns, .rows = 100, .pages = 8 });
    try block.render(gpa, &placement);
    return placement.sink.composed();
}

fn renderedRows(gpa: std.mem.Allocator, block: *Block, columns: usize, skip: usize) !usize {
    const painted = try rendered(gpa, block, columns, skip);
    defer gpa.free(painted);
    return testing.paintedRows(painted);
}

test "a streamed block drops the blank rows it ends on in the formatted and the raw view" {
    const gpa = std.testing.allocator;
    const columns = 20;
    const payloads = [_][2]Block.Source{
        .{ .{ .model = "the answer\n\n  \n" }, .{ .model = "the answer" } },
        .{ .{ .thinking = "the answer\n\n  \n" }, .{ .thinking = "the answer" } },
    };
    for (&payloads) |*pair| for (streamed_modes) |mode| {
        var trailing = try Block.init(gpa, &pair[0]);
        defer trailing.deinit(gpa);
        var tight = try Block.init(gpa, &pair[1]);
        defer tight.deinit(gpa);
        trailing.present(mode);
        tight.present(mode);

        try std.testing.expectEqual(tight.rows(columns), trailing.rows(columns));
        const trailing_paint = try rendered(gpa, &trailing, columns, 0);
        defer gpa.free(trailing_paint);
        const tight_paint = try rendered(gpa, &tight, columns, 0);
        defer gpa.free(tight_paint);
        try std.testing.expectEqualStrings(tight_paint, trailing_paint);
    };

    var blanks_only = try Block.init(gpa, &.{ .model = "\n\n" });
    defer blanks_only.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), blanks_only.rows(columns));
    try std.testing.expectEqual(@as(usize, 1), try renderedRows(gpa, &blanks_only, columns, 0));
}

test "a streamed block drops the blank rows it starts on in the formatted and the raw view" {
    const gpa = std.testing.allocator;
    const columns = 20;
    const payloads = [_][2]Block.Source{
        .{ .{ .model = "\n\n  \nthe answer" }, .{ .model = "the answer" } },
        .{ .{ .thinking = "\n\n  \nthe answer" }, .{ .thinking = "the answer" } },
    };
    for (&payloads) |*pair| for (streamed_modes) |mode| {
        var leading = try Block.init(gpa, &pair[0]);
        defer leading.deinit(gpa);
        var tight = try Block.init(gpa, &pair[1]);
        defer tight.deinit(gpa);
        leading.present(mode);
        tight.present(mode);

        try std.testing.expectEqual(tight.rows(columns), leading.rows(columns));
        const leading_paint = try rendered(gpa, &leading, columns, 0);
        defer gpa.free(leading_paint);
        const tight_paint = try rendered(gpa, &tight, columns, 0);
        defer gpa.free(tight_paint);
        try std.testing.expectEqualStrings(tight_paint, leading_paint);
    };
}

const streamed_modes = [_]Block.Mode{ .{ .verbose = true }, .{ .verbose = true, .raw = true } };

test "a streamed block keeps the indentation of the first line it shows" {
    const gpa = std.testing.allocator;
    var block = try Block.init(gpa, &.{ .model = "\n \n  - nested item\n\n" });
    defer block.deinit(gpa);
    const painted = try rendered(gpa, &block, 40, 0);
    defer gpa.free(painted);
    const plain = try terminal.testing.plainText(gpa, painted);
    defer gpa.free(plain);
    try std.testing.expectEqualStrings("    - nested item", plain);
}

test "user messages preserve blank lines and indentation in a padded purple box" {
    const gpa = std.testing.allocator;
    for ([_]bool{ true, false }) |verbose| {
        var block = try Block.init(gpa, &.{ .user = "\n  first\n\n    last\n" });
        defer block.deinit(gpa);
        block.present(.{ .verbose = verbose });
        const painted = try rendered(gpa, &block, 20, 0);
        defer gpa.free(painted);
        const plain = try terminal.testing.plainText(gpa, painted);
        defer gpa.free(plain);
        var lines = std.mem.splitSequence(u8, plain, "\r\n");
        for ([_][]const u8{ "", "", "  first", "", "    last", "", "" }) |expected|
            try std.testing.expectEqualStrings(expected, std.mem.trimEnd(u8, lines.next().?, " "));
        try std.testing.expect(lines.next() == null);
        try testing.expectShows(painted, &.{"\x1b[35;7m  first"});
        try testing.expectHides(painted, &.{ "\x1b[7m", "\x1b[2m", "\x1b[2;39m" });
        try std.testing.expectEqual(@as(usize, 7), block.rows(20));
    }
}

test "command ranges keep the gutter and every detail through wrapping replay and clipping" {
    const gpa = std.testing.allocator;
    const command = "git diff --check\n  你好👩‍💻 tail\n\nError: command text\nlast-line\n";
    const detail = "Error: Drinky could not run the command because of error AccessDenied.";
    for ([_][]const u8{ "Tool: bash (complete)", "Tool: 読む (complete)" }) |identity| {
        const head = try gpa.print("{s} · File: a/very/long/path.zig", .{identity});
        defer gpa.free(head);
        const text = try gpa.print("{s}\n{s}\n{s}", .{ head, command, detail });
        defer gpa.free(text);
        const source: Block.Source = .{ .tool_result = .{
            .text = text,
            .call = .{ .name = "bash", .arguments = "{}" },
            .metadata = .{
                .identity = .{ .end = identity.len, .role = .success },
                .fields = &.{.{ .end = head.len }},
            },
            .input = .{ .start = head.len + 1, .end = head.len + 1 + command.len },
        } };
        var block = try Block.init(gpa, &source);
        defer block.deinit(gpa);
        for ([_]usize{ 100, 40, 37, 36, 25, 24, 9, 1 }) |columns| {
            const expected_rows = block.rows(columns);
            const command_rows = expected_rows - 1 - terminal.width.rows(detail, columns);
            try std.testing.expect(command_rows >= std.mem.count(u8, command, "\n") + 1);
            const painted = try rendered(gpa, &block, columns, 0);
            defer gpa.free(painted);
            try std.testing.expectEqual(expected_rows, testing.paintedRows(painted));
            var styled = std.mem.splitSequence(u8, painted, "\r\n");
            _ = styled.next().?;
            while (styled.next()) |row|
                try testing.expectShows(row, &.{"\x1b[2;39m"});
            const plain = try terminal.testing.plainText(gpa, painted);
            defer gpa.free(plain);
            var lines = std.mem.splitSequence(u8, plain, "\r\n");
            const header = lines.next().?;
            if (columns == 37) try testing.expectHides(header, &.{"File:"});
            var restored_error: std.ArrayList(u8) = .empty;
            defer restored_error.deinit(gpa);
            var index: usize = 0;
            while (lines.next()) |row| : (index += 1) {
                try std.testing.expect(terminal.width.ofText(row) <= columns);
                if (index < command_rows) continue;
                for (row) |byte|
                    if (byte != ' ') try restored_error.append(gpa, byte);
            }
            try std.testing.expectEqualStrings(
                "Error:DrinkycouldnotrunthecommandbecauseoferrorAccessDenied.",
                restored_error.items,
            );
            if (columns == 100) {
                try testing.expectShows(painted, &.{
                    "\x1b[2;39m$ git diff --check",
                    "\x1b[2;39m    你好👩‍💻 tail",
                    "\x1b[2;39m  Error: command text",
                    "\x1b[2;39m  last-line",
                    "\x1b[0m\r\n\x1b[2;39mError: Drinky",
                });
            }
            const replayed = try rendered(gpa, &block, columns, 0);
            defer gpa.free(replayed);
            try std.testing.expectEqualStrings(painted, replayed);
            const clipped = try rendered(gpa, &block, columns, 2);
            defer gpa.free(clipped);
            try std.testing.expectEqual(expected_rows - 2, testing.paintedRows(clipped));
            var fresh = try Block.init(gpa, &source);
            defer fresh.deinit(gpa);
            const clipped_fresh = try rendered(gpa, &fresh, columns, 2);
            defer gpa.free(clipped_fresh);
            try std.testing.expectEqualStrings(clipped_fresh, clipped);
        }
    }
}

test "user and thinking rows start at the left edge" {
    const gpa = std.testing.allocator;
    var rig: testing.Rig = undefined;
    rig.init(gpa);
    defer rig.deinit();

    var user = try Block.init(gpa, &.{ .user = "a user message that wraps over two rows" });
    defer user.deinit(gpa);
    var thinking = try Block.init(gpa, &.{ .thinking = "reasoning that wraps over two rows" });
    defer thinking.deinit(gpa);

    const columns = 20;
    const placement = try rig.begin(&.{ .columns = columns, .rows = 24, .pages = 8 });
    var second = placement;
    second.id = 1;
    second.base = user.rows(columns);
    try user.render(gpa, &placement);
    try thinking.render(gpa, &second);

    const painted = try rig.painted();
    try expectRowOpensOnText(painted, "a user message that");
    try expectRowOpensOnText(painted, "reasoning that wraps");
}

test "a tool box removes optional metadata and wraps its complete error" {
    const gpa = std.testing.allocator;
    const columns = 20;
    const identity = "Tool: edit (failed)";
    const head = identity ++ " · File: a.zig";
    const detail = "Error: Drinky found old_text more than once. Add more text around it.";
    var block = try Block.init(gpa, &.{ .tool_result = .{
        .text = head ++ "\n" ++ detail,
        .call = .{ .name = "edit", .arguments = "{}" },
        .metadata = .{ .identity = .{ .end = identity.len }, .fields = &.{.{ .end = head.len }} },
    } });
    defer block.deinit(gpa);
    const painted = try rendered(gpa, &block, columns, 0);
    defer gpa.free(painted);
    const plain = try terminal.testing.plainText(gpa, painted);
    defer gpa.free(plain);
    try testing.expectShows(plain, &.{ identity, "around it." });
    try testing.expectHides(plain, &.{ "File:", "\u{2026}" });
    try std.testing.expectEqual(block.rows(columns), testing.paintedRows(painted));
}

test "tool errors stay dim with red identities and complete text across terminal widths" {
    const gpa = std.testing.allocator;
    const detail = "Error: Drinky could not read the file because of error AccessDenied.";
    for ([_][]const u8{ "Tool: read (failed)", "Tool: 読む (failed)" }) |identity| {
        const head = try gpa.print("{s} · File: src/App.zig", .{identity});
        defer gpa.free(head);
        const text = try gpa.print("{s}\n{s}", .{ head, detail });
        defer gpa.free(text);
        var block = try Block.init(gpa, &.{ .tool_result = .{
            .text = text,
            .call = .{ .name = "read", .arguments = "{}" },
            .metadata = .{
                .identity = .{ .end = identity.len, .role = .@"error" },
                .fields = &.{.{ .end = head.len }},
            },
        } });
        defer block.deinit(gpa);
        for ([_]usize{ 80, 40, 20, 1 }) |columns| {
            const painted = try rendered(gpa, &block, columns, 0);
            defer gpa.free(painted);
            var styled = std.mem.splitSequence(u8, painted, "\r\n");
            try testing.expectShows(styled.next().?, &.{"\x1b[31m\x1b[2m"});
            while (styled.next()) |row|
                try testing.expectShows(row, &.{"\x1b[2;39m"});
            const plain = try terminal.testing.plainText(gpa, painted);
            defer gpa.free(plain);
            if (columns == 80) try testing.expectShows(plain, &.{"\r\nError: Drinky"});
            var restored: std.ArrayList(u8) = .empty;
            defer restored.deinit(gpa);
            var lines = std.mem.splitSequence(u8, plain, "\r\n");
            _ = lines.next().?;
            while (lines.next()) |row| {
                try std.testing.expect(terminal.width.ofText(row) <= columns);
                for (row) |byte| if (byte != ' ') try restored.append(gpa, byte);
            }
            try std.testing.expectEqualStrings(
                "Error:DrinkycouldnotreadthefilebecauseoferrorAccessDenied.",
                restored.items,
            );
            const expected_rows = 1 + terminal.width.rows(detail, columns);
            try std.testing.expectEqual(expected_rows, block.rows(columns));
            try std.testing.expectEqual(expected_rows, testing.paintedRows(painted));
            const clipped = try rendered(gpa, &block, columns, 1);
            defer gpa.free(clipped);
            try std.testing.expectEqual(expected_rows - 1, testing.paintedRows(clipped));
        }
    }
}

fn expectRowOpensOnText(painted: []const u8, row: []const u8) !void {
    const start = std.mem.find(u8, painted, row) orelse return error.TestExpectedRow;
    const break_end = if (std.mem.findLast(u8, painted[0..start], "\r\n")) |cut|
        cut + 2
    else
        0;
    try std.testing.expect(start > break_end);
    try std.testing.expect(std.mem.findScalar(u8, painted[break_end..start], ' ') == null);
}

test "a clipped block shows its bottom rows" {
    const gpa = std.testing.allocator;
    var text = try testing.numberedLines(gpa, 40);
    defer text.deinit(gpa);
    var block = try Block.init(gpa, &.{ .model = text.items });
    defer block.deinit(gpa);
    const columns = 20;
    try std.testing.expectEqual(@as(usize, 40), block.rows(columns));
    try std.testing.expectEqual(@as(usize, 15), try renderedRows(gpa, &block, columns, 25));
}

test "a block replays its rows until its text or its width changes" {
    const gpa = std.testing.allocator;
    var block = try Block.init(gpa, &.{ .model = markdown_reply });
    defer block.deinit(gpa);

    const columns = 24;
    const first = try rendered(gpa, &block, columns, 0);
    defer gpa.free(first);
    try std.testing.expectEqual(testing.paintedRows(first), block.rows(columns));

    const replayed = try rendered(gpa, &block, columns, 0);
    defer gpa.free(replayed);
    try std.testing.expectEqualStrings(first, replayed);

    const narrow = try rendered(gpa, &block, 16, 0);
    defer gpa.free(narrow);
    try std.testing.expect(!std.mem.eql(u8, first, narrow));
    try std.testing.expectEqual(testing.paintedRows(narrow), block.rows(16));

    try block.appendText(gpa, "\n\nEpilogue\n");
    const grown = try rendered(gpa, &block, 16, 0);
    defer gpa.free(grown);
    try testing.expectShows(grown, &.{"Epilogue"});
    try std.testing.expectEqual(testing.paintedRows(grown), block.rows(16));
}

test "a replayed block drops the rows that the clip hides" {
    const gpa = std.testing.allocator;
    var text = try testing.numberedLines(gpa, 40);
    defer text.deinit(gpa);
    const columns = 20;

    var fresh = try Block.init(gpa, &.{ .model = text.items });
    defer fresh.deinit(gpa);
    const composed = try rendered(gpa, &fresh, columns, 25);
    defer gpa.free(composed);

    var kept = try Block.init(gpa, &.{ .model = text.items });
    defer kept.deinit(gpa);
    gpa.free(try rendered(gpa, &kept, columns, 0));
    const clipped = try rendered(gpa, &kept, columns, 25);
    defer gpa.free(clipped);
    try std.testing.expectEqualStrings(composed, clipped);
}

const Pinned = struct {
    source: Block.Source,
    role: ?role.Name,
};

test "each block kind paints in the role of its kind" {
    const gpa = std.testing.allocator;
    const pinned = [_]Pinned{
        .{ .source = .{ .intro = "one line" }, .role = .accent },
        .{ .source = .{ .user_note = .{ .text = "one line" } }, .role = .user_note },
        .{ .source = .{ .event = .{ .text = "one line" } }, .role = .accent },
        .{
            .source = .{ .event = .{ .text = "one line", .severity = .warning } },
            .role = .warning,
        },
        .{
            .source = .{ .event = .{ .text = "one line", .severity = .failure } },
            .role = .@"error",
        },
        .{ .source = .{ .user = "one line" }, .role = .user },
        .{
            .source = .{ .tool_result = .{
                .text = "one line",
                .call = .{ .name = "read", .arguments = "{}" },
                .metadata = .{ .identity = .{ .end = "one line".len } },
            } },
            .role = .text,
        },
        .{ .source = .{ .thinking = "one line" }, .role = .muted },
        .{ .source = .{ .model = "one line" }, .role = null },
    };
    var seen: std.EnumSet(Block.Kind) = .empty;
    for (&pinned) |*pin| {
        var block = try Block.init(gpa, &pin.source);
        defer block.deinit(gpa);
        const painted = try rendered(gpa, &block, 40, 0);
        defer gpa.free(painted);
        inline for (comptime std.enums.values(role.Name)) |name| {
            const shown = std.mem.find(u8, painted, role.sequence(name)) != null;
            if (pin.role == name) try std.testing.expect(shown);
            if (pin.role == null and comptime role.paints(name)) try std.testing.expect(!shown);
        }
        seen.insert(pin.source);
    }
    try std.testing.expectEqual(std.enums.values(Block.Kind).len, seen.count());
}

test "the intro block paints the Drinky caption" {
    const gpa = std.testing.allocator;
    var rig: testing.Rig = undefined;
    rig.init(gpa);
    defer rig.deinit();
    var intro = try Block.init(gpa, &.{ .intro = "Enter: Send · Ctrl+D: Quit" });
    defer intro.deinit(gpa);

    const columns = 60;
    try std.testing.expectEqual(@as(usize, 1), intro.rows(columns));
    const placement = try rig.begin(&.{ .columns = columns, .rows = 24, .pages = 8 });
    try intro.render(gpa, &placement);

    const painted = try rig.painted();
    const title = comptime role.sequence(.accent) ++ "Drinky\x1b[0m";
    const legend = comptime role.sequence(.muted) ++ " · Enter: Send";
    try testing.expectShows(painted, &.{title});
    try testing.expectHides(painted, &.{"\x1b[1m"});
    try testing.expectShows(painted, &.{legend});

    try std.testing.expectEqual(@as(usize, 1), intro.rows(14));
}

test "each notice paints the symbol of its kind in its role" {
    const gpa = std.testing.allocator;
    var rig: testing.Rig = undefined;
    rig.init(gpa);
    defer rig.deinit();
    var failure = try Block.init(gpa, &.{ .event = .{ .text = "boom", .severity = .failure } });
    defer failure.deinit(gpa);
    var warning = try Block.init(gpa, &.{ .event = .{
        .text = "pass this state",
        .severity = .warning,
    } });
    defer warning.deinit(gpa);
    var information = try Block.init(gpa, &.{ .event = .{ .text = "all good" } });
    defer information.deinit(gpa);
    var note = try Block.init(gpa, &.{ .user_note = .{ .text = "Skill: zig-style" } });
    defer note.deinit(gpa);

    var placement = try rig.begin(&.{ .columns = 40, .rows = 100, .pages = 8 });
    try failure.render(gpa, &placement);
    placement.id = 1;
    placement.base = 1;
    try warning.render(gpa, &placement);
    placement.id = 2;
    placement.base = 2;
    try information.render(gpa, &placement);
    placement.id = 3;
    placement.base = 3;
    try note.render(gpa, &placement);

    const painted = try rig.painted();
    const accent_sequence = comptime role.sequence(.accent);
    const warning_sequence = comptime role.sequence(.warning);
    const error_sequence = comptime role.sequence(.@"error");
    const note_sequence = comptime role.sequence(.user_note);
    try testing.expectShows(painted, &.{accent_sequence ++ "ℹ all good"});
    try testing.expectShows(painted, &.{warning_sequence ++ "⚠ pass this state"});
    try testing.expectShows(painted, &.{error_sequence ++ "⚠ boom"});
    try testing.expectShows(painted, &.{note_sequence ++ "→ Skill: zig-style"});
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, painted, "ℹ "));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, painted, "⚠ "));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, painted, "→ "));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, painted, error_sequence));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, painted, warning_sequence));
    try testing.expectHides(painted, &.{"Event: "});
    try testing.expectHides(painted, &.{"Error: "});
}

test "an event link paints like a Markdown link on each of its rows" {
    const gpa = std.testing.allocator;
    const url = "https://example.com/a";
    const text = "Open " ++ url ++ " now.";
    var model = try Block.init(gpa, &.{ .model = text });
    defer model.deinit(gpa);
    try expectLinkedRows(gpa, &model, url);

    const cases = [_]struct { severity: Message.Severity, role: role.Name, prefix: []const u8 }{
        .{ .severity = .information, .role = .accent, .prefix = "ℹ " },
        .{ .severity = .warning, .role = .warning, .prefix = "⚠ " },
        .{ .severity = .failure, .role = .@"error", .prefix = "⚠ " },
    };
    inline for (cases) |case| {
        var event = try Block.init(gpa, &.{ .event = .{
            .text = text,
            .severity = case.severity,
            .link = .{ .start = "Open ".len, .end = "Open ".len + url.len },
        } });
        defer event.deinit(gpa);
        try expectLinkedRows(gpa, &event, url);
        const painted = try rendered(gpa, &event, 40, 0);
        defer gpa.free(painted);
        const shown = comptime role.sequence(case.role);
        try testing.expectShows(painted, &.{shown ++ case.prefix ++ "Open "});
        try testing.expectShows(painted, &.{link_close ++ shown ++ " now."});
    }
}

const link_close = terminal.escape.link_reset ++ "\x1b[0m";

fn expectLinkedRows(gpa: std.mem.Allocator, block: *Block, comptime url: []const u8) !void {
    const open = comptime role.sequence(.link) ++ "\x1b[4m" ++ terminal.escape.link_set ++ url ++
        terminal.escape.string_end;
    for ([_]usize{ 40, 10 }) |columns| {
        const painted = try rendered(gpa, block, columns, 0);
        defer gpa.free(painted);
        var linked: std.ArrayList(u8) = .empty;
        defer linked.deinit(gpa);
        var rest: []const u8 = painted;
        while (std.mem.find(u8, rest, open)) |at| {
            rest = rest[at + open.len ..];
            const end = std.mem.find(u8, rest, link_close) orelse return error.TestUnclosedLink;
            try linked.appendSlice(gpa, rest[0..end]);
            rest = rest[end + link_close.len ..];
        }
        try std.testing.expectEqualStrings(url, linked.items);
    }
}

test "a work summary reduces to one row and takes the color of its state" {
    const gpa = std.testing.allocator;
    var block = try Block.init(gpa, &.{ .tool_result = .{
        .text = "Tool: read (complete)",
        .call = .{ .name = "read", .arguments = "{}" },
        .metadata = .{ .identity = .{ .end = "Tool: read (complete)".len } },
    } });
    defer block.deinit(gpa);
    block.present(.{ .verbose = false });
    block.presentWork(&.{
        .elapsed_ms = 3_000,
        .state = .{ .closed = .{ .status = .complete, .tool_call_count = 1 } },
    });
    const cases = [_]struct { columns: usize, expected: []const u8 }{
        .{ .columns = 80, .expected = "Work: complete · Time: 3s · Tool calls: 1" },
        .{ .columns = 41, .expected = "Work: complete · Time: 3s · Tool calls: 1" },
        .{ .columns = 40, .expected = "Work: complete · Time: 3s" },
        .{ .columns = 25, .expected = "Work: complete · Time: 3s" },
        .{ .columns = 24, .expected = "Work: complete" },
        .{ .columns = 14, .expected = "Work: complete" },
        .{ .columns = 13, .expected = "Work: comple…" },
        .{ .columns = 7, .expected = "Work: …" },
        .{ .columns = 1, .expected = "…" },
    };
    for (cases) |case| {
        const painted = try rendered(gpa, &block, case.columns, 0);
        defer gpa.free(painted);
        const plain = try terminal.testing.plainText(gpa, painted);
        defer gpa.free(plain);
        try std.testing.expectEqualStrings(case.expected, std.mem.trimEnd(u8, plain, " "));
        if (case.columns == 1) {
            try testing.expectShows(painted, &.{"\x1b[32m\x1b[2m…"});
        } else {
            try testing.expectShows(painted, &.{"\x1b[32m\x1b[2mWork: "});
        }
        try testing.expectHides(plain, &.{"Tool: read"});
        try std.testing.expectEqual(@as(usize, 1), block.rows(case.columns));
        try std.testing.expectEqual(@as(usize, 1), testing.paintedRows(painted));
    }

    block.presentWork(&.{ .elapsed_ms = 0, .state = .{ .open = .{
        .actor = .agent,
        .phase = .waiting,
    } } });
    const running = try rendered(gpa, &block, 80, 0);
    defer gpa.free(running);
    const plain = try terminal.testing.plainText(gpa, running);
    defer gpa.free(plain);
    try std.testing.expectEqualStrings(
        "Work: agent waits for the model · Time: 0s",
        std.mem.trimEnd(u8, plain, " "),
    );
    try testing.expectShows(running, &.{"\x1b[36m\x1b[2mWork: agent waits for the model"});
}

test "an open work summary words each phase with a verb and keeps a command description" {
    const fields = " · Time: 0s · Model: a/m · Effort: low";
    const cases = [_]struct { phase: application.ToolProgress.Phase, expected: []const u8 }{
        .{ .phase = .starting, .expected = "Work: subagent starts" ++ fields },
        .{ .phase = .waiting, .expected = "Work: subagent waits for the model" ++ fields },
        .{ .phase = .thinking, .expected = "Work: subagent thinks" ++ fields },
        .{ .phase = .writing, .expected = "Work: subagent writes text" ++ fields },
        .{ .phase = .retrying, .expected = "Work: subagent retries the request" ++ fields },
        .{
            .phase = .{ .calling = &.{ "read", "grep" } },
            .expected = "Work: subagent calls read, grep" ++ fields,
        },
        .{
            .phase = .{ .running = .{
                .names = &.{"bash"},
                .command = .{ .description = " Run the\n tests " },
            } },
            .expected = "Work: subagent runs bash: Run the tests" ++ fields,
        },
        .{
            .phase = .{ .running = .{
                .names = &.{"bash"},
                .command = .{ .description = " \t\n" },
            } },
            .expected = "Work: subagent runs bash" ++ fields,
        },
    };
    for (cases) |case| {
        const summary: Work.Summary = .{ .elapsed_ms = 0, .state = .{ .open = .{
            .actor = .{ .subagent = .{
                .agent = .{ .model = "a/m", .effort = .low },
                .context = null,
            } },
            .phase = case.phase,
        } } };
        const row = summary.row();
        try std.testing.expectEqualStrings(case.expected, row.text());
    }
}

test "user notes keep one row while session events can use multiple rows" {
    const gpa = std.testing.allocator;
    const identity = "Skill: zig-style";
    const text = identity ++ " · File: a long path · with a separator/SKILL.md";
    var note = try Block.init(gpa, &.{ .user_note = .{
        .text = text,
        .metadata = .{ .identity = .{ .end = identity.len }, .fields = &.{.{ .end = text.len }} },
    } });
    defer note.deinit(gpa);
    var sentence = try Block.init(gpa, &.{ .user_note = .{
        .text = "Drinky asked the model to continue from the committed work.",
    } });
    defer sentence.deinit(gpa);
    var event = try Block.init(gpa, &.{ .event = .{
        .text = "Drinky could not complete the request. Details: a complete final-word.",
        .severity = .failure,
    } });
    defer event.deinit(gpa);
    for ([_]bool{ true, false }) |verbose| {
        note.present(.{ .verbose = verbose });
        sentence.present(.{ .verbose = verbose });
        event.present(.{ .verbose = verbose });
        const painted = try rendered(gpa, &note, 40, 0);
        defer gpa.free(painted);
        const plain = try terminal.testing.plainText(gpa, painted);
        defer gpa.free(plain);
        try std.testing.expectEqualStrings("→ Skill: zig-style", plain);
        try std.testing.expectEqual(@as(usize, 1), note.rows(40));
        const sentence_paint = try rendered(gpa, &sentence, 30, 0);
        defer gpa.free(sentence_paint);
        try testing.expectShows(sentence_paint, &.{"…"});
        try std.testing.expectEqual(@as(usize, 1), sentence.rows(30));
        const event_paint = try rendered(gpa, &event, 30, 0);
        defer gpa.free(event_paint);
        try testing.expectShows(event_paint, &.{"final-word."});
        try std.testing.expect(event.rows(30) > 1);
    }
}

test "metadata truncates only its mandatory segment across narrow Unicode widths" {
    const gpa = std.testing.allocator;
    const identity = "Tool: 読む (complete)";
    const file = identity ++ " · File: a · b.zig";
    const text = file ++ " · Lines: 3";
    var block = try Block.init(gpa, &.{ .tool_result = .{
        .text = text,
        .call = .{ .name = "read", .arguments = "{}" },
        .metadata = .{
            .identity = .{ .end = identity.len },
            .fields = &.{ .{ .end = file.len }, .{ .end = text.len } },
        },
    } });
    defer block.deinit(gpa);
    for (1..80) |columns| {
        const painted = try rendered(gpa, &block, columns, 0);
        defer gpa.free(painted);
        const plain = try terminal.testing.plainText(gpa, painted);
        defer gpa.free(plain);
        try std.testing.expectEqual(@as(usize, 1), block.rows(columns));
        try std.testing.expectEqual(@as(usize, 1), testing.paintedRows(painted));
        const maybe_expected: ?[]const u8 = if (terminal.width.ofText(text) <= columns)
            text
        else if (terminal.width.ofText(file) <= columns)
            file
        else if (terminal.width.ofText(identity) <= columns)
            identity
        else
            null;
        if (maybe_expected) |expected| {
            try std.testing.expectEqualStrings(expected, std.mem.trimEnd(u8, plain, " "));
        } else {
            try std.testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, plain, " "), "…"));
        }
    }
}

test "a clipped block streams into a warmed frame without allocating" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const gpa = failing.allocator();

    var rig: testing.Rig = undefined;
    rig.init(gpa);
    defer rig.deinit();

    var text = try testing.numberedLines(std.testing.allocator, 60);
    defer text.deinit(std.testing.allocator);
    try text.append(std.testing.allocator, '\n');
    try text.appendSlice(std.testing.allocator, markdown_reply);
    var block = try Block.init(gpa, &.{ .model = text.items });
    defer block.deinit(gpa);
    const columns = 20;

    for (0..2) |_| {
        const placement = try rig.begin(&.{ .columns = columns, .rows = 100, .pages = 8 });
        try block.render(gpa, &placement);
        _ = try rig.painted();
    }
    block.release(gpa);
    rig.out.clearRetainingCapacity();

    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;

    const placement = try rig.begin(&.{ .columns = columns, .rows = 100, .pages = 8, .skip = 30 });
    try block.render(gpa, &placement);

    const painted = try rig.painted();
    try testing.expectShows(painted, &.{"L30"});
    try testing.expectShows(painted, &.{"L59"});
    try testing.expectShows(painted, &.{"const answer = 42;"});
    try testing.expectHides(painted, &.{"L0"});
    try testing.expectHides(painted, &.{"L29"});
}
