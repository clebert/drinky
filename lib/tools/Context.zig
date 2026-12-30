const std = @import("std");

const core = @import("core");

const Sandbox = @import("Sandbox.zig");
const SkillGuard = @import("SkillGuard.zig");

const Context = @This();

gpa: std.mem.Allocator,
host: Host,
sink: core.Runner.Sink,
variables: []const core.Runner.Variable = &.{},
deadline: core.timeout.Deadline = .unbounded,
skill_guard: ?*SkillGuard = null,
history: []const core.Conversation.Item = &.{},
usage: core.Tool.Progress.Context = .{ .tokens = null, .window = null },

pub const Error = error{ Canceled, OutOfMemory, WriteFailed };

pub const model_variable = "DRINKY_MODEL";
pub const effort_variable = "DRINKY_EFFORT";

pub const Host = struct {
    io: std.Io,
    environ: std.process.Environ = .empty,
    bash: Bash = .{},
    search: Search = .{},
    document: ?[]const u8 = null,
    sandbox: ?*const Sandbox = null,
    executable: ?[]const u8 = null,
};

pub const Bash = struct {
    lines_max: usize = 2000,
    bytes_max: usize = 50 * 1024,
    timeout_ms: u64 = 120_000,

    pub const timeout_ms_min = 1_000;
    pub const timeout_ms_max = 60 * std.time.ms_per_min;
};

const Search = struct {
    entries_max: usize = 1_000_000,
    bytes_read_max: usize = 256 << 20,
};

pub fn changeRefusal(self: *const Context, path: []const u8) core.Runner.Error!?core.Tool.Output {
    const guard = self.skill_guard orelse return null;
    return guard.refusal(&self.skillCheck(path));
}

pub fn queueSkill(self: *const Context, path: []const u8) core.Runner.Error!void {
    const guard = self.skill_guard orelse return;
    try guard.queue(&self.skillCheck(path));
}

fn skillCheck(self: *const Context, path: []const u8) SkillGuard.CheckOptions {
    return .{
        .gpa = self.gpa,
        .io = self.host.io,
        .deadline = self.deadline,
        .path = path,
        .history = self.history,
    };
}

pub fn sessionVariables(
    model_value: []const u8,
    effort_value: core.Provider.Effort,
) [2]core.Runner.Variable {
    return .{
        .{ .name = model_variable, .value = model_value },
        .{ .name = effort_variable, .value = @tagName(effort_value) },
    };
}

pub fn variable(self: *const Context, name: []const u8) ?[]const u8 {
    for (self.variables) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry.value;
    }
    return null;
}
