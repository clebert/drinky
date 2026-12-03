const Settings = @This();

window_pages: usize = window_pages_default,
verbose: bool = false,
mcp_access: bool = false,
gauge: Gauge = .{},
animation: Animation = .orbit,

pub const window_pages_default: usize = 8;
pub const window_pages_min: usize = 1;
pub const window_pages_max: usize = 64;

pub const Animation = enum { orbit, sweep, chomp };

pub const Gauge = struct {
    percent_warning: f64 = 75,
    percent_error: f64 = 90,

    pub const percent_min: f64 = 0;
    pub const percent_max: f64 = 100;
};

pub const Display = struct {
    window_pages: usize,
    gauge: Gauge,
    animation: Animation,
};

pub fn display(self: *const Settings) Display {
    return .{ .window_pages = self.window_pages, .gauge = self.gauge, .animation = self.animation };
}
