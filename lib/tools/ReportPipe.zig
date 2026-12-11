const std = @import("std");

const core = @import("core");

const process = @import("process.zig");
const testing = @import("testing.zig");

const ReportPipe = @This();

reader: std.Io.File,
writer: ?std.Io.File,

pub const environment = "DRINKY_REPORT_FD";
pub const names_max = 4;

const header = "drinky\x00\x06";
const prefix_bytes = header.len + 1 + 2;
const atomic_bytes_max = 512;
const payload_bytes_max = atomic_bytes_max - prefix_bytes;
const system_attempts_max = 64;
const name_bytes_max = 32;
const description_bytes_max = 256;

comptime {
    const tools_bytes = 1 + 1 + names_max * (1 + name_bytes_max) + 1 + 2 + description_bytes_max +
        1 + 8 + 8;
    std.debug.assert(tools_bytes <= payload_bytes_max);
}

pub const Error = error{ InvalidReport, ReportUnavailable };

pub const Report = union(enum) {
    cost: f64,
    phase: core.Tool.Progress.Phase,
    quota: core.Provider.Quota,
    credits: core.Provider.Credits,
    context: core.Tool.Progress.Context,
};

const Kind = enum(u8) { cost = 1, phase = 2, quota = 3, credits = 4, context = 5 };

const PhaseTag = std.meta.Tag(core.Tool.Progress.Phase);

pub const Writer = struct {
    file: std.Io.File,

    pub fn fromEnvironment(io: std.Io, value: []const u8) Error!Writer {
        const handle = std.fmt.parseInt(std.posix.fd_t, value, 10) catch
            return error.InvalidReport;
        if (handle <= std.posix.STDERR_FILENO) return error.InvalidReport;
        const file: std.Io.File = .{ .handle = handle, .flags = .{ .nonblocking = true } };
        const stat = file.stat(io) catch return error.ReportUnavailable;
        if (stat.kind != .named_pipe) return error.InvalidReport;
        setFlags(handle, .{ .command = std.posix.F.SETFD, .flags = std.posix.FD_CLOEXEC }) catch
            return error.ReportUnavailable;
        nonblocking(handle) catch return error.ReportUnavailable;
        return .{ .file = file };
    }

    pub fn send(self: Writer, report: *const Report) Error!void {
        var record: [atomic_bytes_max]u8 = undefined;
        var payload: std.Io.Writer = .fixed(record[prefix_bytes..]);
        const kind: Kind = switch (report.*) {
            .cost => |amount| cost: {
                if (!valid(amount)) return error.InvalidReport;
                payload.writeInt(u64, @bitCast(amount), .little) catch unreachable;
                break :cost .cost;
            },
            .phase => |*phase| phase: {
                writePhase(&payload, phase) catch unreachable;
                break :phase .phase;
            },
            .quota => |*quota| quota: {
                for (windows(quota)) |maybe_window| {
                    const window = maybe_window orelse continue;
                    if (!validPercent(window.used_percent)) return error.InvalidReport;
                }
                writeQuota(&payload, quota) catch unreachable;
                break :quota .quota;
            },
            .credits => |credits| credits: {
                if (!valid(credits.total) or !valid(credits.used)) return error.InvalidReport;
                payload.writeInt(u64, @bitCast(credits.total), .little) catch unreachable;
                payload.writeInt(u64, @bitCast(credits.used), .little) catch unreachable;
                break :credits .credits;
            },
            .context => |context| context: {
                writeOptional(u64, &payload, context.tokens) catch unreachable;
                writeOptional(u64, &payload, context.window) catch unreachable;
                break :context .context;
            },
        };
        @memcpy(record[0..header.len], header);
        record[header.len] = @backingInt(kind);
        const length: u16 = @intCast(payload.buffered().len);
        std.mem.writeInt(u16, record[header.len + 1 ..][0..2], length, .little);
        const bytes = record[0 .. prefix_bytes + length];
        const room: Room = switch (report.*) {
            .cost => .wait,
            .phase, .quota, .credits, .context => .drop,
        };
        for (0..system_attempts_max) |_| {
            const result = std.posix.system.write(self.file.handle, bytes.ptr, bytes.len);
            switch (std.posix.errno(result)) {
                .SUCCESS => {
                    if (result != bytes.len) return error.ReportUnavailable;
                    return;
                },
                .INTR => continue,
                .AGAIN => switch (room) {
                    .wait => try self.awaitRoom(),
                    .drop => return error.ReportUnavailable,
                },
                else => return error.ReportUnavailable,
            }
        }
        return error.ReportUnavailable;
    }

    fn awaitRoom(self: Writer) Error!void {
        var descriptors = [_]std.posix.pollfd{.{
            .fd = self.file.handle,
            .events = std.posix.POLL.OUT,
            .revents = 0,
        }};
        _ = std.posix.poll(&descriptors, -1) catch return error.ReportUnavailable;
    }
};

const Room = enum { wait, drop };

pub const Decoder = struct {
    record: [atomic_bytes_max]u8 = undefined,
    length: usize = 0,
    names: [names_max][]const u8 = undefined,

    pub const Decoded = struct { consumed: usize, report: ?Report };

    pub fn decode(self: *Decoder, data: []const u8) Error!Decoded {
        return self.take(data) catch |err| {
            self.length = 0;
            return err;
        };
    }

    fn take(self: *Decoder, data: []const u8) Error!Decoded {
        var consumed: usize = 0;
        for (0..2) |_| {
            const payload_bytes = if (self.length < prefix_bytes) 0 else self.payloadLength();
            const needed = prefix_bytes + payload_bytes;
            const count = @min(data.len - consumed, needed - self.length);
            @memcpy(self.record[self.length..][0..count], data[consumed..][0..count]);
            self.length += count;
            consumed += count;
            if (self.length < needed) return .{ .consumed = consumed, .report = null };
            if (needed == prefix_bytes) {
                const known = std.mem.eql(u8, self.record[0..header.len], header);
                if (!known) return error.InvalidReport;
                if (self.payloadLength() > payload_bytes_max) return error.InvalidReport;
                if (self.payloadLength() > 0) continue;
            }
            self.length = 0;
            const kind = std.enums.fromInt(Kind, self.record[header.len]) orelse
                return error.InvalidReport;
            var payload: std.Io.Reader = .fixed(self.record[prefix_bytes..needed]);
            const report = self.read(kind, &payload) catch return error.InvalidReport;
            if (payload.bufferedLen() != 0) return error.InvalidReport;
            return .{ .consumed = consumed, .report = report };
        }
        unreachable;
    }

    fn payloadLength(self: *const Decoder) u16 {
        return std.mem.readInt(u16, self.record[header.len + 1 ..][0..2], .little);
    }

    pub fn finish(self: *const Decoder) Error!void {
        if (self.length != 0) return error.InvalidReport;
    }

    fn read(self: *Decoder, kind: Kind, payload: *std.Io.Reader) !Report {
        switch (kind) {
            .cost => {
                const amount: f64 = @bitCast(try payload.takeInt(u64, .little));
                if (!valid(amount)) return error.InvalidReport;
                return .{ .cost = amount };
            },
            .phase => {
                const tag = std.enums.fromInt(PhaseTag, try payload.takeByte()) orelse
                    return error.InvalidReport;
                return .{ .phase = switch (tag) {
                    .starting => .starting,
                    .waiting => .waiting,
                    .thinking => .thinking,
                    .writing => .writing,
                    .retrying => .retrying,
                    .calling => .{ .calling = try self.readNames(payload) },
                    .running => try self.readTools(payload),
                } };
            },
            .quota => {
                const primary = try readWindow(payload);
                return .{ .quota = .{ .primary = primary, .secondary = try readWindow(payload) } };
            },
            .credits => {
                const total: f64 = @bitCast(try payload.takeInt(u64, .little));
                const used: f64 = @bitCast(try payload.takeInt(u64, .little));
                if (!valid(total) or !valid(used)) return error.InvalidReport;
                return .{ .credits = .{ .total = total, .used = used } };
            },
            .context => {
                const tokens = try readOptional(u64, payload);
                const window = try readOptional(u64, payload);
                return .{ .context = .{ .tokens = tokens, .window = window } };
            },
        }
    }

    fn readNames(self: *Decoder, payload: *std.Io.Reader) ![]const []const u8 {
        const count = try payload.takeByte();
        if (count > names_max) return error.InvalidReport;
        for (self.names[0..count]) |*name| {
            const length = try payload.takeByte();
            if (length > name_bytes_max) return error.InvalidReport;
            name.* = try payload.take(length);
            if (!std.unicode.utf8ValidateSlice(name.*)) return error.InvalidReport;
        }
        return self.names[0..count];
    }

    fn readTools(self: *Decoder, payload: *std.Io.Reader) !core.Tool.Progress.Phase {
        const names = try self.readNames(payload);
        if (!try readPresence(payload)) return .{ .running = .{ .names = names, .command = null } };
        const length = try payload.takeInt(u16, .little);
        if (length > description_bytes_max) return error.InvalidReport;
        const description = try payload.take(length);
        if (!std.unicode.utf8ValidateSlice(description)) return error.InvalidReport;
        const timing: ?core.Tool.Progress.Timing = if (try readPresence(payload)) timing: {
            const started_ms = try payload.takeInt(i64, .little);
            const deadline_ms = try payload.takeInt(i64, .little);
            if (started_ms < 0 or deadline_ms < started_ms) return error.InvalidReport;
            break :timing .{ .started_ms = started_ms, .deadline_ms = deadline_ms };
        } else null;
        return .{ .running = .{
            .names = names,
            .command = .{ .description = description, .timing = timing },
        } };
    }
};

fn readWindow(payload: *std.Io.Reader) !?core.Provider.Quota.Window {
    if (!try readPresence(payload)) return null;
    const used_percent: f64 = @bitCast(try payload.takeInt(u64, .little));
    if (!validPercent(used_percent)) return error.InvalidReport;
    return .{
        .used_percent = used_percent,
        .window_minutes = try readOptional(u32, payload),
        .reset_seconds = try readOptional(u64, payload),
    };
}

fn readOptional(comptime Int: type, payload: *std.Io.Reader) !?Int {
    if (!try readPresence(payload)) return null;
    return try payload.takeInt(Int, .little);
}

fn readPresence(payload: *std.Io.Reader) !bool {
    return switch (try payload.takeByte()) {
        0 => false,
        1 => true,
        else => error.InvalidReport,
    };
}

fn writeQuota(
    payload: *std.Io.Writer,
    quota: *const core.Provider.Quota,
) std.Io.Writer.Error!void {
    for (windows(quota)) |maybe_window| {
        const window = maybe_window orelse {
            try payload.writeByte(0);
            continue;
        };
        try payload.writeByte(1);
        try payload.writeInt(u64, @bitCast(window.used_percent), .little);
        try writeOptional(u32, payload, window.window_minutes);
        try writeOptional(u64, payload, window.reset_seconds);
    }
}

fn writeOptional(
    comptime Int: type,
    payload: *std.Io.Writer,
    maybe_value: ?Int,
) std.Io.Writer.Error!void {
    const value = maybe_value orelse return payload.writeByte(0);
    try payload.writeByte(1);
    try payload.writeInt(Int, value, .little);
}

fn windows(quota: *const core.Provider.Quota) [2]?core.Provider.Quota.Window {
    return .{ quota.primary, quota.secondary };
}

fn writePhase(
    payload: *std.Io.Writer,
    phase: *const core.Tool.Progress.Phase,
) std.Io.Writer.Error!void {
    try payload.writeByte(@backingInt(std.meta.activeTag(phase.*)));
    const tools = switch (phase.*) {
        .starting, .waiting, .thinking, .writing, .retrying => return,
        .calling => |names| return writeNames(payload, names),
        .running => |*tools| tools,
    };
    try writeNames(payload, tools.names);
    const command = if (tools.command) |*command| command else return payload.writeByte(0);
    const description = command.description;
    const shown = core.text.validPrefix(
        description[0..@min(description.len, description_bytes_max)],
    );
    try payload.writeByte(1);
    try payload.writeInt(u16, @intCast(shown.len), .little);
    try payload.writeAll(shown);
    const timing = command.timing orelse return payload.writeByte(0);
    try payload.writeByte(1);
    try payload.writeInt(i64, timing.started_ms, .little);
    try payload.writeInt(i64, timing.deadline_ms, .little);
}

fn writeNames(payload: *std.Io.Writer, names: []const []const u8) std.Io.Writer.Error!void {
    const sent = names[0..@min(names.len, names_max)];
    try payload.writeByte(@intCast(sent.len));
    for (sent) |name| {
        const shown = core.text.validPrefix(name[0..@min(name.len, name_bytes_max)]);
        try payload.writeByte(@intCast(shown.len));
        try payload.writeAll(shown);
    }
}

pub fn init() std.Io.Threaded.PipeError!ReportPipe {
    const files = try process.pipe();
    return .{ .reader = files[0], .writer = files[1] };
}

pub fn closeWriter(self: *ReportPipe, io: std.Io) void {
    if (self.writer) |file| file.close(io);
    self.writer = null;
}

pub fn deinit(self: *ReportPipe, io: std.Io) void {
    self.closeWriter(io);
    self.reader.close(io);
}

pub fn readQueued(self: *ReportPipe, buffer: []u8) Error!usize {
    nonblocking(self.reader.handle) catch return error.ReportUnavailable;
    for (0..system_attempts_max) |_| {
        const result = std.posix.system.read(self.reader.handle, buffer.ptr, buffer.len);
        switch (std.posix.errno(result)) {
            .SUCCESS => return @intCast(result),
            .INTR => continue,
            .AGAIN => return 0,
            else => return error.ReportUnavailable,
        }
    }
    return error.ReportUnavailable;
}

pub fn inherit(handle: std.posix.fd_t) error{ SystemResources, Unexpected }!void {
    try setFlags(handle, .{ .command = std.posix.F.SETFD, .flags = 0 });
}

fn valid(amount: f64) bool {
    return std.math.isFinite(amount) and amount >= 0 and amount <= core.Provider.amount_usd_max;
}

fn validPercent(percent: f64) bool {
    return std.math.isFinite(percent) and percent >= 0 and percent <= 100;
}

fn nonblocking(handle: std.posix.fd_t) error{ SystemResources, Unexpected }!void {
    const flags: std.posix.O = .{ .NONBLOCK = true };
    try setFlags(handle, .{ .command = std.posix.F.SETFL, .flags = @bitCast(flags) });
}

fn setFlags(
    handle: std.posix.fd_t,
    options: struct { command: i32, flags: u32 },
) error{ SystemResources, Unexpected }!void {
    for (0..system_attempts_max) |_| {
        const result = std.posix.system.fcntl(handle, options.command, options.flags);
        switch (std.posix.errno(result)) {
            .SUCCESS => return,
            .INTR => continue,
            else => |err| return std.posix.unexpectedErrno(err),
        }
    }
    return error.SystemResources;
}

test "the report pipe carries costs, phases, quotas, credits, and contexts in split records" {
    const io = std.testing.io;
    var pipe = try init();
    defer pipe.deinit(io);
    const writer = try testing.reportWriter(&pipe);
    const long_name = core.text.repeat("n", name_bytes_max + 8);
    const long_description = core.text.repeat("d", description_bytes_max + 8);
    const quota: core.Provider.Quota = .{
        .primary = .{ .used_percent = 12.5, .window_minutes = 300, .reset_seconds = 3_180 },
        .secondary = .{ .used_percent = 100 },
    };
    const partial_quota: core.Provider.Quota = .{
        .secondary = .{ .used_percent = 0, .window_minutes = 10_080 },
    };
    try writer.send(&.{ .cost = 0.42 });
    try writer.send(&.{ .phase = .thinking });
    const timing: core.Tool.Progress.Timing = .{ .started_ms = 42_000, .deadline_ms = 162_000 };
    try writer.send(&.{ .phase = .{ .running = .{
        .names = &.{ "bash", long_name, "c", "d", "e" },
        .command = .{ .description = long_description, .timing = timing },
    } } });
    try writer.send(&.{ .phase = .{ .running = .{
        .names = &.{"bash"},
        .command = .{ .description = "Build the project" },
    } } });
    try writer.send(&.{ .phase = .{ .running = .{ .names = &.{"read"}, .command = null } } });
    try writer.send(&.{ .phase = .{ .calling = &.{ "grep", long_name, "c", "d", "e" } } });
    try writer.send(&.{ .quota = quota });
    try writer.send(&.{ .quota = partial_quota });
    try writer.send(&.{ .credits = .{ .total = 10, .used = 2.864085024 } });
    try writer.send(&.{ .context = .{ .tokens = 45_000, .window = 128_000 } });
    try writer.send(&.{ .context = .{ .tokens = null, .window = null } });
    pipe.closeWriter(io);

    var decoder: Decoder = .{};
    var seen: usize = 0;
    var buffer: [3]u8 = undefined;
    while (true) {
        const count = pipe.reader.readStreaming(io, &.{&buffer}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        var offset: usize = 0;
        while (offset < count) {
            const decoded = try decoder.decode(buffer[offset..count]);
            offset += decoded.consumed;
            const report = decoded.report orelse continue;
            switch (seen) {
                0 => try std.testing.expectEqual(@as(f64, 0.42), report.cost),
                1 => try std.testing.expect(report.phase == .thinking),
                2 => {
                    const tools = report.phase.running;
                    try std.testing.expectEqual(@as(usize, names_max), tools.names.len);
                    try std.testing.expectEqualStrings("bash", tools.names[0]);
                    const cut_name = long_name[0..name_bytes_max];
                    try std.testing.expectEqualStrings(cut_name, tools.names[1]);
                    const command = tools.command.?;
                    const cut_description = long_description[0..description_bytes_max];
                    try std.testing.expectEqualStrings(cut_description, command.description);
                    const expected: ?core.Tool.Progress.Timing = timing;
                    try std.testing.expectEqual(expected, command.timing);
                },
                3 => {
                    const command = report.phase.running.command.?;
                    try std.testing.expectEqualStrings("Build the project", command.description);
                    try std.testing.expect(command.timing == null);
                },
                4 => {
                    const tools = report.phase.running;
                    try std.testing.expectEqualStrings("read", tools.names[0]);
                    try std.testing.expect(tools.command == null);
                },
                5 => {
                    const names = report.phase.calling;
                    try std.testing.expectEqual(@as(usize, names_max), names.len);
                    try std.testing.expectEqualStrings("grep", names[0]);
                    try std.testing.expectEqualStrings(long_name[0..name_bytes_max], names[1]);
                },
                6 => try std.testing.expectEqualDeep(quota, report.quota),
                7 => try std.testing.expectEqualDeep(partial_quota, report.quota),
                8 => try std.testing.expectEqual(
                    core.Provider.Credits{ .total = 10, .used = 2.864085024 },
                    report.credits,
                ),
                9 => try std.testing.expectEqual(
                    core.Tool.Progress.Context{ .tokens = 45_000, .window = 128_000 },
                    report.context,
                ),
                10 => try std.testing.expectEqual(
                    core.Tool.Progress.Context{ .tokens = null, .window = null },
                    report.context,
                ),
                else => return error.TestUnexpectedResult,
            }
            seen += 1;
        }
    }
    try decoder.finish();
    try std.testing.expectEqual(@as(usize, 11), seen);
}

fn framed(buffer: *[atomic_bytes_max]u8, kind: Kind, payload: []const u8) []const u8 {
    @memcpy(buffer[0..header.len], header);
    buffer[header.len] = @backingInt(kind);
    std.mem.writeInt(u16, buffer[header.len + 1 ..][0..2], @intCast(payload.len), .little);
    @memcpy(buffer[prefix_bytes..][0..payload.len], payload);
    return buffer[0 .. prefix_bytes + payload.len];
}

test "a full pipe drops a phase report and keeps a cost until the reader makes room" {
    const io = std.testing.io;
    var pipe = try init();
    defer pipe.deinit(io);
    const writer = try testing.reportWriter(&pipe);
    var sent: usize = 0;
    var full = false;
    for (0..65_536) |_| {
        writer.send(&.{ .phase = .thinking }) catch |err| {
            try std.testing.expectEqual(error.ReportUnavailable, err);
            full = true;
            break;
        };
        sent += 1;
    }
    try std.testing.expect(full);
    var future = try io.concurrent(readAll, .{&pipe});
    var joined = false;
    defer if (!joined) {
        pipe.closeWriter(io);
        _ = future.await(io) catch {};
    };
    try writer.send(&.{ .cost = 3 });
    pipe.closeWriter(io);
    const received = try future.await(io);
    joined = true;
    try std.testing.expectEqual(sent * (prefix_bytes + 1) + prefix_bytes + 8, received);
    try std.testing.expectError(error.ReportUnavailable, writer.send(&.{ .cost = 3 }));
}

fn readAll(pipe: *ReportPipe) std.Io.File.ReadStreamingError!usize {
    var buffer: [4096]u8 = undefined;
    var total: usize = 0;
    while (true) {
        total += pipe.reader.readStreaming(std.testing.io, &.{&buffer}) catch |err| switch (err) {
            error.EndOfStream => return total,
            else => |known| return known,
        };
    }
}

test "a queued read takes the bytes that wait in the pipe and returns at once without bytes" {
    const io = std.testing.io;
    var pipe = try init();
    defer pipe.deinit(io);
    const writer = try testing.reportWriter(&pipe);
    try writer.send(&.{ .cost = 0.5 });
    var buffer: [64]u8 = undefined;
    const count = try pipe.readQueued(&buffer);
    var decoder: Decoder = .{};
    const decoded = try decoder.decode(buffer[0..count]);
    try std.testing.expectEqual(@as(f64, 0.5), decoded.report.?.cost);
    try std.testing.expectEqual(@as(usize, 0), try pipe.readQueued(&buffer));
}

test "a report descriptor cannot name a regular file" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "report", .{});
    defer file.close(io);
    var handle_buffer: [32]u8 = undefined;
    const value = try std.mem.print(&handle_buffer, "{d}", .{file.handle});
    try std.testing.expectError(error.InvalidReport, Writer.fromEnvironment(io, value));
}

test "the report pipe rejects invalid charges, descriptors, records, and incomplete records" {
    const io = std.testing.io;
    var pipe = try init();
    defer pipe.deinit(io);
    const writer = try testing.reportWriter(&pipe);
    const invalid_amounts = [_]f64{
        -1, std.math.nan(f64), std.math.inf(f64), core.Provider.amount_usd_max + 1,
    };
    for (invalid_amounts) |amount| {
        try std.testing.expectError(error.InvalidReport, writer.send(&.{ .cost = amount }));
        var record: [prefix_bytes + 8]u8 = undefined;
        @memcpy(record[0..header.len], header);
        record[header.len] = @backingInt(Kind.cost);
        std.mem.writeInt(u16, record[header.len + 1 ..][0..2], 8, .little);
        std.mem.writeInt(u64, record[prefix_bytes..][0..8], @bitCast(amount), .little);
        var decoder: Decoder = .{};
        try std.testing.expectError(error.InvalidReport, decoder.decode(&record));
    }
    for ([_][]const u8{ "", "-1", "2", "text" }) |invalid| {
        try std.testing.expectError(error.InvalidReport, Writer.fromEnvironment(io, invalid));
    }
    var partial: Decoder = .{};
    _ = try partial.decode("partial");
    try std.testing.expectError(error.InvalidReport, partial.finish());
    var malformed: Decoder = .{};
    try std.testing.expectError(error.InvalidReport, malformed.decode("malformed record"));
    var unknown: Decoder = .{};
    const unknown_phase = header ++ [_]u8{ @backingInt(Kind.phase), 1, 0, 9 };
    try std.testing.expectError(error.InvalidReport, unknown.decode(unknown_phase));
}

test "the report pipe rejects a command timing before zero or with a deadline before its start" {
    var record_buffer: [atomic_bytes_max]u8 = undefined;
    var payload_buffer: [payload_bytes_max]u8 = undefined;
    const timings = [_]core.Tool.Progress.Timing{
        .{ .started_ms = -1, .deadline_ms = 5 },
        .{ .started_ms = 10, .deadline_ms = 9 },
    };
    for (&timings) |*timing| {
        var payload: std.Io.Writer = .fixed(&payload_buffer);
        try writePhase(&payload, &.{ .running = .{
            .names = &.{"bash"},
            .command = .{ .description = "Build the project", .timing = timing.* },
        } });
        var decoder: Decoder = .{};
        const record = framed(&record_buffer, .phase, payload.buffered());
        try std.testing.expectError(error.InvalidReport, decoder.decode(record));
    }
}

test "the report pipe rejects a quota share outside 0 to 100, a bad flag, and bad credits" {
    const io = std.testing.io;
    var pipe = try init();
    defer pipe.deinit(io);
    const writer = try testing.reportWriter(&pipe);
    var record_buffer: [atomic_bytes_max]u8 = undefined;
    var payload_buffer: [payload_bytes_max]u8 = undefined;
    for ([_]f64{ -1, 100.5, std.math.nan(f64), std.math.inf(f64) }) |percent| {
        const quota: core.Provider.Quota = .{ .secondary = .{ .used_percent = percent } };
        try std.testing.expectError(error.InvalidReport, writer.send(&.{ .quota = quota }));
        var payload: std.Io.Writer = .fixed(&payload_buffer);
        try writeQuota(&payload, &quota);
        var decoder: Decoder = .{};
        const record = framed(&record_buffer, .quota, payload.buffered());
        try std.testing.expectError(error.InvalidReport, decoder.decode(record));
    }
    var flagged: Decoder = .{};
    const bad_flag = framed(&record_buffer, .quota, &.{ 2, 0 });
    try std.testing.expectError(error.InvalidReport, flagged.decode(bad_flag));
    for ([_]f64{ -1, std.math.nan(f64), core.Provider.amount_usd_max + 1 }) |amount| {
        const credits: core.Provider.Credits = .{ .total = 10, .used = amount };
        try std.testing.expectError(error.InvalidReport, writer.send(&.{ .credits = credits }));
        var payload: std.Io.Writer = .fixed(&payload_buffer);
        try payload.writeInt(u64, @bitCast(credits.total), .little);
        try payload.writeInt(u64, @bitCast(credits.used), .little);
        var decoder: Decoder = .{};
        const record = framed(&record_buffer, .credits, payload.buffered());
        try std.testing.expectError(error.InvalidReport, decoder.decode(record));
    }
}

test "a rejected record leaves the decoder ready for the next record" {
    var decoder: Decoder = .{};
    const oversized = header ++ [_]u8{ @backingInt(Kind.phase), 0xff, 0xff };
    try std.testing.expectError(error.InvalidReport, decoder.decode(oversized));
    const padding = core.text.repeat("x", atomic_bytes_max + 100);
    try std.testing.expectError(error.InvalidReport, decoder.decode(padding));
    const thinking = header ++ [_]u8{ @backingInt(Kind.phase), 1, 0, 2 };
    const decoded = try decoder.decode(thinking);
    try std.testing.expect(decoded.report.?.phase == .thinking);
}
