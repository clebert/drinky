const std = @import("std");

const accounts = @import("accounts");
const core = @import("core");

const Choice = @import("Choice.zig");

const Clients = @This();

gpa: std.mem.Allocator,
leases: std.ArrayList(Lease),
current: ?Current,
configured: ?Choice,

const Current = struct {
    client: *accounts.Client,
    account: usize,
};

const Lease = struct {
    client: *accounts.Client,
    references: usize,
};

pub fn init(gpa: std.mem.Allocator) Clients {
    return .{ .gpa = gpa, .leases = .empty, .current = null, .configured = null };
}

pub fn deinit(self: *Clients) void {
    for (self.leases.items) |lease| self.destroy(lease.client);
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
    const client = try self.gpa.create(accounts.Client);
    errdefer self.gpa.destroy(client);
    try registry.open(client, account);
    self.leases.appendAssumeCapacity(.{ .client = client, .references = 1 });
    self.current = .{ .client = client, .account = account };
}

pub fn close(self: *Clients) void {
    const maybe_current = self.current;
    self.current = null;
    self.configured = null;
    if (maybe_current) |current| self.release(current.client.provider());
}

pub fn addSetup(self: *Clients, choice: *const Choice) void {
    const current = self.current.?;
    self.configured = choice.*;
    for (self.leases.items) |*lease| {
        if (lease.client != current.client) continue;
        lease.references += 1;
        return;
    }
    unreachable;
}

pub fn release(self: *Clients, provider: core.Provider) void {
    for (self.leases.items, 0..) |*lease, index| {
        if (lease.client.provider().ptr != provider.ptr) continue;
        lease.references -= 1;
        if (lease.references == 0) self.destroy(self.leases.swapRemove(index).client);
        return;
    }
    unreachable;
}

fn destroy(self: *Clients, client: *accounts.Client) void {
    client.deinit();
    self.gpa.destroy(client);
}
