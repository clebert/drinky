const std = @import("std");

const core = @import("core");
const tools = @import("tools");

const Live = @This();

calls: []const Call = &.{},
thinking: bool = false,

pub const Call = struct {
    name: []const u8,
    argument_bytes: usize,
    opened_ms: i64,
    phase: Phase,

    pub const Phase = union(enum) {
        pending,
        running: Running,
    };

    pub const Running = struct {
        subject: ?tools.Registry.Description.Subject,
        progress: ?core.Tool.Progress = null,
    };

    pub fn dupe(self: *const Call, gpa: std.mem.Allocator) error{OutOfMemory}!Call {
        const name = try gpa.dupe(u8, self.name);
        errdefer gpa.free(name);
        const phase: Phase = switch (self.phase) {
            .pending => .pending,
            .running => |running| running: {
                const subject: ?tools.Registry.Description.Subject =
                    if (running.subject) |subject| .{
                        .kind = subject.kind,
                        .text = try gpa.dupe(u8, subject.text),
                    } else null;
                errdefer if (subject) |kept| gpa.free(kept.text);
                break :running .{ .running = .{
                    .subject = subject,
                    .progress = if (running.progress) |*progress| try progress.dupe(gpa) else null,
                } };
            },
        };
        return .{
            .name = name,
            .argument_bytes = self.argument_bytes,
            .opened_ms = self.opened_ms,
            .phase = phase,
        };
    }

    pub fn deinit(self: *const Call, gpa: std.mem.Allocator) void {
        gpa.free(self.name);
        switch (self.phase) {
            .pending => {},
            .running => |running| {
                if (running.subject) |subject| gpa.free(subject.text);
                if (running.progress) |*progress| progress.deinit(gpa);
            },
        }
    }
};

pub fn dupe(self: *const Live, gpa: std.mem.Allocator) error{OutOfMemory}!Live {
    const calls = try gpa.alloc(Call, self.calls.len);
    errdefer gpa.free(calls);
    var count: usize = 0;
    errdefer for (calls[0..count]) |*call| call.deinit(gpa);
    for (self.calls, calls) |*source, *target| {
        target.* = try source.dupe(gpa);
        count += 1;
    }
    return .{ .calls = calls, .thinking = self.thinking };
}

pub fn deinit(self: *const Live, gpa: std.mem.Allocator) void {
    for (self.calls) |*call| call.deinit(gpa);
    gpa.free(self.calls);
}

pub fn activity(self: *const Live, names: [][]const u8) ?core.Tool.Progress.Phase {
    if (self.thinking) return .thinking;
    if (self.calls.len == 0) return null;
    const running = for (self.calls) |*call| {
        if (call.phase == .running) break true;
    } else false;
    var count: usize = 0;
    var command: ?[]const u8 = null;
    for (self.calls) |*call| {
        switch (call.phase) {
            .pending => if (running) continue,
            .running => |*started| if (started.subject) |subject| switch (subject.kind) {
                .command => command = command orelse subject.text,
                .path, .pattern, .prompt => {},
            },
        }
        const listed = for (names[0..count]) |name| {
            if (std.mem.eql(u8, name, call.name)) break true;
        } else false;
        if (listed or count == names.len) continue;
        names[count] = call.name;
        count += 1;
    }
    if (!running) return .{ .calling = names[0..count] };
    return .{ .running = .{ .names = names[0..count], .command = command } };
}

test "a live copy releases every partial allocation" {
    try std.testing.checkAllAllocationFailures(
        core.testing.no_resize_allocator,
        checkCopyAllocations,
        .{},
    );
}

fn checkCopyAllocations(gpa: std.mem.Allocator) !void {
    const live: Live = .{ .calls = &.{
        .{ .name = "read", .argument_bytes = 4, .opened_ms = 1, .phase = .pending },
        .{ .name = "bash", .argument_bytes = 9, .opened_ms = 2, .phase = .{ .running = .{
            .subject = .{ .kind = .command, .text = "git push" },
        } } },
        .{ .name = "subagent", .argument_bytes = 9, .opened_ms = 3, .phase = .{ .running = .{
            .subject = .{ .kind = .prompt, .text = "Review." },
            .progress = .{ .subagent = .{
                .agent = .{ .model = "openai-api-key/gpt-5.6-sol", .effort = .high },
                .phase = .{ .running = .{ .names = &.{"bash"}, .command = "zig build" } },
                .phase_started_ms = 3,
                .reports = 1,
            } },
        } } },
    } };
    const copy = try live.dupe(gpa);
    defer copy.deinit(gpa);
    try std.testing.expectEqualStrings("git push", copy.calls[1].phase.running.subject.?.text);
}

test "a live activity puts thinking first and names only the running calls while a call runs" {
    const pending_read = liveCall("read", .pending);
    const pending_grep = liveCall("grep", .pending);
    const running_read = liveCall("read", .{ .running = .{
        .subject = .{ .kind = .path, .text = "a.zig" },
    } });
    const running_bash = liveCall("bash", .{ .running = .{
        .subject = .{ .kind = .command, .text = "zig build" },
    } });
    const cases = [_]struct {
        live: Live,
        names_max: usize = 4,
        expected: ?core.Tool.Progress.Phase,
    }{
        .{ .live = .{}, .expected = null },
        .{ .live = .{ .calls = &.{pending_read}, .thinking = true }, .expected = .thinking },
        .{
            .live = .{ .calls = &.{ pending_read, pending_grep, pending_read } },
            .expected = .{ .calling = &.{ "read", "grep" } },
        },
        .{
            .live = .{ .calls = &.{ pending_read, pending_grep } },
            .names_max = 1,
            .expected = .{ .calling = &.{"read"} },
        },
        .{
            .live = .{ .calls = &.{ pending_grep, running_read, running_read } },
            .expected = .{ .running = .{ .names = &.{"read"}, .command = null } },
        },
        .{
            .live = .{ .calls = &.{ running_bash, pending_read } },
            .expected = .{ .running = .{ .names = &.{"bash"}, .command = "zig build" } },
        },
    };
    for (&cases) |*case| {
        var buffer: [4][]const u8 = undefined;
        const shown = case.live.activity(buffer[0..case.names_max]);
        const expected = if (case.expected) |*expected| expected else {
            try std.testing.expect(shown == null);
            continue;
        };
        try std.testing.expect((shown orelse return error.TestUnexpectedResult).eql(expected));
    }
}

fn liveCall(name: []const u8, call_phase: Call.Phase) Call {
    return .{ .name = name, .argument_bytes = 0, .opened_ms = 0, .phase = call_phase };
}
