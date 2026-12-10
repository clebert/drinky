const Settings = @This();

window_pages: usize = window_pages_default,
verbose: bool = false,
raw: bool = false,

pub const window_pages_default: usize = 8;
pub const window_pages_min: usize = 1;
pub const window_pages_max: usize = 64;

pub const Display = struct {
    window_pages: usize,
};

pub fn display(self: *const Settings) Display {
    return .{ .window_pages = self.window_pages };
}
