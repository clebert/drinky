const std = @import("std");

const core = @import("core");

const Context = @import("Context.zig");
const format = @import("format.zig");
const fs = @import("fs.zig");
const output = @import("output.zig");
const parse = @import("parse.zig");
const testing = @import("testing.zig");

pub const lines_max = 2000;
pub const bytes_max = 50 * 1024;

pub const spec: core.Tool = .{
    .name = "read",
    .description = std.fmt.comptimePrint(
        "Read a UTF-8 text file. A page holds at most {d} lines or {d} KiB of file data, " ++
            "including line breaks. Use offset and limit to read a large file in parts. " ++
            "A notice after the page gives the next offset.",
        .{ lines_max, @divExact(bytes_max, 1024) },
    ),
    .parameters = &.{
        .{
            .name = "path",
            .type = .string,
            .required = true,
            .description = "Path to the file (relative or absolute)",
        },
        .{
            .name = "offset",
            .type = .integer,
            .description = "1-indexed number of the first line to read (default: 1)",
        },
        .{ .name = "limit", .type = .integer, .description = "Maximum number of lines to read" },
    },
};

const Input = struct {
    path: []const u8,
    offset: usize = 1,
    limit: ?usize = null,
};

comptime {
    parse.check(Input, spec.parameters);
}

pub fn run(context: *const Context, input_json: []const u8) Context.Error!core.Tool.Output {
    const gpa = context.gpa;
    const parsed = switch (try parse.input(Input, gpa, input_json)) {
        .valid => |parsed| parsed,
        .invalid => |*problem| return problem.failure(gpa, spec.name),
    };
    defer parsed.deinit();
    const path = parsed.value.path;
    const offset = parsed.value.offset;
    const limit = parsed.value.limit;

    const data = fs.readFile(gpa, context.host.io, &context.deadline, path) catch |err|
        return fs.readFailure(gpa, err, "read", path);
    defer gpa.free(data);

    if (!format.isText(data)) {
        return output.failure(
            gpa,
            .path_not_text,
            "Drinky cannot read {s} because it is not a UTF-8 text file.",
            .{path},
        );
    }

    const total = format.lines(data);
    const start = if (offset > 0) offset - 1 else 0;
    if (start >= total and !(total == 0 and start == 0)) {
        return output.failure(
            gpa,
            .invalid_arguments,
            "Line offset {d} is after the last line in {s}. The file has {d} line{s}.",
            .{ offset, path, total, core.text.pluralSuffix(total) },
        );
    }
    const shown_max = @min(limit orelse lines_max, lines_max);
    if (shown_max == 0)
        return output.failure(gpa, .invalid_arguments, "Set limit to 1 or more.", .{});

    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    var index: usize = 0;
    var shown: usize = 0;
    var truncated = false;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| : (index += 1) {
        if (index >= total) break;
        if (index < start) continue;
        if (shown >= shown_max) break;
        const newline = index + 1 < total or data[data.len - 1] == '\n';
        if (out.written().len + line.len + @intFromBool(newline) > bytes_max) {
            if (shown > 0) break;
            const prefix = format.truncate(line, bytes_max);
            try out.writer.writeAll(prefix);
            shown = 1;
            truncated = prefix.len < line.len;
            if (truncated) {
                try out.writer.print(
                    "\n\n[Line {d} is longer than {d} bytes. Drinky truncated it.]",
                    .{ index + 1, bytes_max },
                );
            } else {
                try out.writer.print(
                    "\n\n[Line {d} reached the byte limit. Drinky omitted its newline.]",
                    .{index + 1},
                );
            }
            break;
        }
        try out.writer.writeAll(line);
        if (newline) try out.writer.writeByte('\n');
        shown += 1;
    }
    const end = start + shown;
    if (end < total) {
        const written = out.written();
        const separator =
            if (written.len > 0 and written[written.len - 1] == '\n') "\n" else "\n\n";
        try out.writer.print(
            "{s}[Drinky shows lines {d}–{d} of {d}. Use offset={d} to continue.]",
            .{ separator, start + 1, end, total, end + 1 },
        );
    }

    var result: core.Tool.Output = .{ .content = try out.toOwnedSlice() };
    errdefer result.deinit(gpa);
    try context.queueSkill(path);
    result.measures.put(.lines, shown);
    result.measures.put(.line_first, start + 1);
    result.measures.put(.lines_total, total);
    if (truncated) result.conditions.insert(.line_truncated);
    return result;
}

test "read of missing file reports an error" {
    const context: Context = .{
        .sink = testing.discard_sink,
        .gpa = std.testing.allocator,
        .host = .{ .io = std.testing.io },
    };
    const result = try run(&context,
        \\{"path":"/definitely/not/here.txt"}
    );
    defer result.deinit(std.testing.allocator);
    try testing.expectConditions(&result, &.{.path_missing});
    try testing.expectMeasures(&result, &.{});
}

const TestFile = struct {
    name: []const u8 = "f.txt",
    data: []const u8,
    offset: ?usize = null,
    limit: ?usize = null,
};

fn readTestFile(file: *const TestFile) !core.Tool.Output {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = file.name, .data = file.data });

    var path_buffer: [64]u8 = undefined;
    const path = try std.mem.print(&path_buffer, ".zig-cache/tmp/{s}/{s}", .{
        tmp.sub_path, file.name,
    });
    var input_buffer: [128]u8 = undefined;
    var input: std.Io.Writer = .fixed(&input_buffer);
    try std.json.Stringify.value(.{
        .path = path,
        .offset = file.offset,
        .limit = file.limit,
    }, .{ .emit_null_optional_fields = false }, &input);
    return run(&.{
        .sink = testing.discard_sink,
        .gpa = std.testing.allocator,
        .host = .{ .io = std.testing.io },
    }, input.buffered());
}

test "read paginates and points at the next offset" {
    const result = try readTestFile(&.{ .data = "one\ntwo\nthree", .limit = 1 });
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(!result.hasFailure());
    try std.testing.expect(std.mem.startsWith(u8, result.content, "one\n"));
    try std.testing.expect(std.mem.find(u8, result.content, "Use offset=2 to continue") != null);
    try testing.expectMeasures(&result, &.{
        .{ .lines, 1 },
        .{ .line_first, 1 },
        .{ .lines_total, 3 },
    });
    try testing.expectConditions(&result, &.{});
}

test "read measures a fully shown file" {
    const result = try readTestFile(&.{ .data = "one\ntwo\nthree" });
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(!result.hasFailure());
    try testing.expectMeasures(&result, &.{
        .{ .lines, 3 },
        .{ .line_first, 1 },
        .{ .lines_total, 3 },
    });
}

test "read does not count a trailing newline as an empty line" {
    const result = try readTestFile(&.{ .data = "one\n" });
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("one\n", result.content);
    try testing.expectMeasures(&result, &.{
        .{ .lines, 1 },
        .{ .line_first, 1 },
        .{ .lines_total, 1 },
    });
}

test "read measures an empty file as zero lines" {
    const result = try readTestFile(&.{ .data = "" });
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("", result.content);
    try testing.expectMeasures(&result, &.{
        .{ .lines, 0 },
        .{ .line_first, 1 },
        .{ .lines_total, 0 },
    });
}

test "read rejects an offset past the end of the file and names its line count" {
    const cases = [_]struct { name: []const u8, data: []const u8, count: []const u8 }{
        .{ .name = "two.txt", .data = "one\ntwo", .count = "The file has 2 lines." },
        .{ .name = "one.txt", .data = "one\n", .count = "The file has 1 line." },
    };
    for (&cases) |*case| {
        const result = try readTestFile(&.{
            .name = case.name,
            .data = case.data,
            .offset = 100000,
        });
        defer result.deinit(std.testing.allocator);
        try testing.expectConditions(&result, &.{.invalid_arguments});
        try std.testing.expectStringEndsWith(result.content, case.count);
    }
}

test "read rejects a zero limit" {
    const result = try readTestFile(&.{ .data = "one", .limit = 0 });
    defer result.deinit(std.testing.allocator);
    try testing.expectConditions(&result, &.{.invalid_arguments});
}

test "read rejects a binary or non-UTF-8 file" {
    const cases = [_]TestFile{
        .{ .name = "bin.dat", .data = "a\x00b" },
        .{ .name = "latin1.txt", .data = "caf\xE9" },
    };
    for (&cases) |*file| {
        const result = try readTestFile(file);
        defer result.deinit(std.testing.allocator);
        try testing.expectConditions(&result, &.{.path_not_text});
        try std.testing.expect(
            std.mem.find(u8, result.content, "not a UTF-8 text file") != null,
        );
    }
}

test "read rejects an oversized file" {
    const gpa = std.testing.allocator;
    const data = try gpa.alloc(u8, fs.file_bytes_max + 1);
    defer gpa.free(data);
    @memset(data, 'a');
    const result = try readTestFile(&.{ .name = "big.txt", .data = data });
    defer result.deinit(gpa);
    try testing.expectConditions(&result, &.{.path_too_large});
    try std.testing.expect(std.mem.find(u8, result.content, "larger than") != null);
}

test "read stops at the byte cap with a next-offset hint" {
    const gpa = std.testing.allocator;
    const data = try gpa.alloc(u8, 60 * 1024);
    defer gpa.free(data);
    @memset(data, 'x');
    for (0..60) |index| data[index * 1024 + 1023] = '\n';
    const result = try readTestFile(&.{ .name = "wide.txt", .data = data });
    defer result.deinit(gpa);
    try std.testing.expect(!result.hasFailure());
    try std.testing.expect(result.content.len <= bytes_max + 128);
    try std.testing.expect(
        std.mem.find(u8, result.content, "Use offset=51 to continue") != null,
    );
    try testing.expectMeasures(&result, &.{
        .{ .lines, 50 },
        .{ .line_first, 1 },
        .{ .lines_total, 60 },
    });
}

test "read counts the final newline against the byte limit" {
    const data = core.text.repeat("x", bytes_max) ++ "\n";
    const exact = try readTestFile(&.{ .data = data[1..] });
    defer exact.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(data[1..], exact.content);
    try testing.expectConditions(&exact, &.{});

    const over = try readTestFile(&.{ .data = data });
    defer over.deinit(std.testing.allocator);
    try testing.expectConditions(&over, &.{});
    try std.testing.expectEqualStrings(
        data[0..bytes_max] ++ "\n\n[Line 1 reached the byte limit. Drinky omitted its newline.]",
        over.content,
    );
}

test "read reports an omitted newline separately from the next offset" {
    const line = core.text.repeat("x", bytes_max);
    const result = try readTestFile(&.{ .data = "a\n" ++ line ++ "\nb", .offset = 2 });
    defer result.deinit(std.testing.allocator);
    try testing.expectConditions(&result, &.{});
    try std.testing.expectEqualStrings(
        line ++ "\n\n[Line 2 reached the byte limit. Drinky omitted its newline.]" ++
            "\n\n[Drinky shows lines 2–2 of 3. Use offset=3 to continue.]",
        result.content,
    );
}

test "read moves a line to the next page when only its newline would exceed the limit" {
    const tail = core.text.repeat("y", bytes_max - 2) ++ "\n";
    const data = "x\n" ++ tail;
    const first = try readTestFile(&.{ .data = data });
    defer first.deinit(std.testing.allocator);
    try std.testing.expectEqual(1, first.measures.get(.lines).?);
    try std.testing.expectEqualStrings(
        "x\n\n[Drinky shows lines 1–1 of 2. Use offset=2 to continue.]",
        first.content,
    );
    const second = try readTestFile(&.{ .data = data, .offset = 2 });
    defer second.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(tail, second.content);
}

test "read truncates to the line cap by default" {
    try expectLineCap(.{});
}

test "read clamps an explicit limit to the line cap" {
    try expectLineCap(.{ .limit = 100000 });
}

fn expectLineCap(options: struct { limit: ?usize = null }) !void {
    const lines: [lines_max + 100][2]u8 = @splat("x\n".*);
    const result = try readTestFile(&.{
        .name = "many.txt",
        .data = std.mem.asBytes(&lines),
        .limit = options.limit,
    });
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(!result.hasFailure());
    try std.testing.expect(
        std.mem.find(u8, result.content, "Use offset=2001 to continue") != null,
    );
}

test "read canceled while opening propagates" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "f.txt", .data = "one" });
    var input_buffer: [128]u8 = undefined;
    const input = try std.mem.print(&input_buffer,
        \\{{"path":".zig-cache/tmp/{s}/f.txt"}}
    , .{tmp.sub_path});
    var cancel: testing.CancelIo = .init(.file_open);
    const context: Context = .{
        .sink = testing.discard_sink,
        .gpa = gpa,
        .host = .{ .io = cancel.io() },
    };
    try std.testing.expectError(error.Canceled, run(&context, input));
}

test "a read whose file never opens fails at the time limit" {
    const gpa = std.testing.allocator;
    var stall: testing.StallIo = undefined;
    stall.init(gpa, .{ .open_file = "f.txt" });
    defer stall.deinit();
    const context: Context = .{
        .sink = testing.discard_sink,

        .gpa = gpa,
        .host = .{ .io = stall.io() },
        .deadline = .start(stall.io(), fs.timeout_ms),
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "f.txt", .data = "one" });
    var input_buffer: [128]u8 = undefined;
    const input = try std.mem.print(&input_buffer,
        \\{{"path":".zig-cache/tmp/{s}/f.txt"}}
    , .{tmp.sub_path});

    const result = try run(&context, input);
    defer result.deinit(gpa);
    var expected_buffer: [192]u8 = undefined;
    const expected = try std.mem.print(
        &expected_buffer,
        "Drinky could not read .zig-cache/tmp/{s}/f.txt because the file system did not " ++
            "respond within 10 seconds.",
        .{tmp.sub_path},
    );
    try std.testing.expectEqualStrings(expected, result.content);
    try testing.expectConditions(&result, &.{.timed_out});
    try std.testing.expect(stall.canceled.load(.acquire));
}

test "read truncates a single line longer than the byte cap" {
    const gpa = std.testing.allocator;
    const line = try gpa.alloc(u8, bytes_max + 100);
    defer gpa.free(line);
    @memset(line, 'a');
    const result = try readTestFile(&.{ .name = "long.txt", .data = line });
    defer result.deinit(gpa);
    try std.testing.expect(!result.hasFailure());
    try std.testing.expect(result.content.len < bytes_max + 100);
    try std.testing.expect(std.mem.find(u8, result.content, "truncated") != null);
    try testing.expectConditions(&result, &.{.line_truncated});
    try testing.expectMeasures(&result, &.{
        .{ .lines, 1 },
        .{ .line_first, 1 },
        .{ .lines_total, 1 },
    });
}
