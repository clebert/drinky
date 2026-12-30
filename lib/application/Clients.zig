const std = @import("std");

const accounts = @import("accounts");
const core = @import("core");

const Choice = @import("Choice.zig");

const Clients = @This();

gpa: std.mem.Allocator,
leases: std.ArrayList(*Lease),
current: ?*Lease,
configured: ?Choice,

const Lease = struct {
    client: accounts.Client,
    account: usize,
    references: usize,
};

pub fn init(gpa: std.mem.Allocator) Clients {
    return .{ .gpa = gpa, .leases = .empty, .current = null, .configured = null };
}

pub fn deinit(self: *Clients) void {
    for (self.leases.items) |lease| self.destroy(lease);
    self.leases.deinit(self.gpa);
    self.* = undefined;
}

pub fn select(
    self: *Clients,
    registry: *accounts.Registry,
    maybe_account: ?usize,
) error{ SignedOut, OutOfMemory }!void {
    const current_account = if (self.current) |current| current.account else null;
    if (maybe_account == current_account) return;
    self.close();
    const account = maybe_account orelse return;
    try self.leases.ensureUnusedCapacity(self.gpa, 1);
    const lease = try self.gpa.create(Lease);
    errdefer self.gpa.destroy(lease);
    lease.* = .{ .client = undefined, .account = account, .references = 1 };
    try registry.open(&lease.client, account);
    self.leases.appendAssumeCapacity(lease);
    self.current = lease;
}

pub fn close(self: *Clients) void {
    const maybe_current = self.current;
    self.current = null;
    self.configured = null;
    if (maybe_current) |current| self.release(current.client.provider());
}

pub fn addSetup(self: *Clients, choice: *const Choice) void {
    self.current.?.references += 1;
    self.configured = choice.*;
}

pub fn release(self: *Clients, provider: core.Provider) void {
    for (self.leases.items, 0..) |lease, index| {
        if (lease.client.provider().ptr != provider.ptr) continue;
        lease.references -= 1;
        if (lease.references == 0) self.destroy(self.leases.swapRemove(index));
        return;
    }
    unreachable;
}

fn destroy(self: *Clients, lease: *Lease) void {
    lease.client.deinit();
    self.gpa.destroy(lease);
}
