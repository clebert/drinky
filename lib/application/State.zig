const std = @import("std");
const accounts = @import("accounts");
const Choice = @import("Choice.zig");
const Record = @import("Record.zig");

const State = @This();

work: Work = .idle,
offer: Offer = .none,
notice: ?Record.Event = null,
notice_id: u64 = 0,
choice: Choice,
branch: ?[]const u8 = null,

pub const Work = union(enum) {
    idle,
    turn: Turn,
    sign_in: SignIn,
    sign_out: SignOut,
    fetch: u64,

    pub fn operation(self: *const Work) ?u64 {
        return switch (self.*) {
            .idle => null,
            .turn => |turn| turn.operation,
            .sign_in => |sign_in| sign_in.operation,
            .sign_out => |sign_out| sign_out.operation,
            .fetch => |id| id,
        };
    }
};
pub const Turn = struct { operation: u64, waiting: usize, context_paused: bool = false };
pub const SignOut = struct { operation: u64, account: usize };
pub const SignIn = struct {
    operation: u64,
    account: usize,
    server: ?accounts.Servers.Name = null,
    callback: bool,
};
pub const Offer = union(enum) {
    none,
    retry,
    removal: Removal,

    pub const Removal = struct { turn: u64, mutated: bool };
};

pub fn dupe(self: *const State, gpa: std.mem.Allocator) error{OutOfMemory}!State {
    var result = self.*;
    result.branch = try Record.dupeData(gpa, self.branch);
    errdefer Record.freeData(gpa, &result.branch);
    result.notice = if (self.notice) |*notice| try notice.dupe(gpa) else null;
    return result;
}

pub fn deinit(self: *const State, gpa: std.mem.Allocator) void {
    Record.freeData(gpa, &self.branch);
    if (self.notice) |*notice| notice.deinit(gpa);
}
