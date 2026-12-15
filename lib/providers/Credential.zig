const std = @import("std");

const Credential = @This();

ptr: *anyopaque,
vtable: *const VTable,

pub const Token = struct {
    value: []const u8,
    account_id: ?[]const u8 = null,

    pub fn deinit(self: *const Token, gpa: std.mem.Allocator) void {
        gpa.free(self.value);
        if (self.account_id) |id| gpa.free(id);
    }
};

pub const VTable = struct {
    token: *const fn (ptr: *anyopaque, gpa: std.mem.Allocator) Error!?Token,
    renew: *const fn (ptr: *anyopaque, attempted: *const Token) Error!bool,
    reject: ?*const fn (ptr: *anyopaque, attempted: *const Token) std.Io.Cancelable!void = null,
};

pub const Error = error{
    Canceled,
    OutOfMemory,
    NotAuthenticated,
    Rejected,
    Network,
    CredentialStoreFailed,
    InvalidClientConfiguration,
};

pub fn token(self: Credential, gpa: std.mem.Allocator) Error!?Token {
    return self.vtable.token(self.ptr, gpa);
}

pub fn renew(self: Credential, attempted: *const Token) Error!bool {
    return self.vtable.renew(self.ptr, attempted);
}

pub fn reject(self: Credential, attempted: ?*const Token) std.Io.Cancelable!bool {
    const block = self.vtable.reject orelse return false;
    if (attempted) |used| try block(self.ptr, used);
    return true;
}
