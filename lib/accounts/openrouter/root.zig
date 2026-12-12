const std = @import("std");

pub const credits = @import("credits.zig");
pub const key = @import("key.zig");
pub const models = @import("models.zig");

test {
    std.testing.refAllDecls(@This());
}
