const std = @import("std");

const core = @import("core");

const Sandbox = @import("Sandbox.zig");

const Context = @This();

gpa: std.mem.Allocator,
host: Host,
sink: core.Runner.Sink,
variables: []const core.Runner.Variable = &.{},
deadline: core.timeout.Deadline = .unbounded,

pub const Error = error{ Canceled, OutOfMemory, WriteFailed, InvalidArguments };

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
