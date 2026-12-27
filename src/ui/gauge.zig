const std = @import("std");
const application = @import("application");

const paint = @import("paint.zig");
const role = @import("role.zig");

pub const Form = enum { full, short };

pub const context_label = "Context: ";

const percent_warning: f64 = 75;
const percent_error: f64 = 90;

pub fn quotaPressure(used_percent: f64) ?role.Name {
    if (used_percent >= percent_error) return .@"error";
    if (used_percent >= percent_warning) return .warning;
    return null;
}

pub fn writeContext(writer: *std.Io.Writer, options: *const struct {
    context: application.ToolProgress.Context,
    form: Form,
}) std.Io.Writer.Error!?paint.Metadata.Field.Accent {
    try writer.writeAll(context_label);
    const tokens = options.context.tokens orelse {
        try writer.writeAll("unknown");
        return null;
    };
    const window = options.context.window orelse {
        try writeTokens(writer, tokens);
        return null;
    };
    const percent = if (window > 0) asFloat(tokens) / asFloat(window) * 100.0 else 0.0;
    const shown = @round(percent);
    const start = writer.buffered().len;
    try writer.print("{d:.0}%", .{shown});
    if (options.form == .full) {
        try writer.writeAll(" (");
        try writeTokens(writer, tokens);
        try writer.writeByte('/');
        try writeTokens(writer, window);
        try writer.writeByte(')');
    }
    const pressure = options.context.pressure() orelse return null;
    return .{ .start = start, .role = if (pressure.critical) .@"error" else .warning };
}

fn writeTokens(writer: *std.Io.Writer, count: u64) std.Io.Writer.Error!void {
    const thousand = 1000;
    const million = 1000 * thousand;
    if (count < thousand) return writer.print("{d}", .{count});
    if (count < 10 * thousand) return writer.print("{d:.1}k", .{asFloat(count) / 1000.0});
    if (count < million) return writer.print("{d}k", .{@divFloor(count +| 500, thousand)});
    if (count < 10 * million) return writer.print("{d:.1}M", .{asFloat(count) / 1_000_000.0});
    return writer.print("{d}M", .{@divFloor(count +| 500 * thousand, million)});
}

fn asFloat(count: u64) f64 {
    return @floatFromInt(count);
}
