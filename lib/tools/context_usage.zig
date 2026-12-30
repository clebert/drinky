const std = @import("std");

const core = @import("core");

const Context = @import("Context.zig");

pub const spec: core.Tool = .{
    .name = "context_usage",
    .description = "Report the context window size, tokens used, and estimated tokens left at " ++
        "the last measurement. The counts exclude later tool results.",
    .parameters = &.{},
};

pub fn run(context: *const Context, _: []const u8) Context.Error!core.Tool.Output {
    var out: std.Io.Writer.Allocating = .init(context.gpa);
    errdefer out.deinit();
    try writeTokens(&out.writer, "Context window: ", context.usage.window);
    try writeTokens(&out.writer, "\nUsed at last measurement: ", context.usage.tokens);
    try writeTokens(&out.writer, "\nEstimated remaining: ", context.usage.remainingTokens());
    return .{ .content = try out.toOwnedSlice() };
}

fn writeTokens(writer: *std.Io.Writer, label: []const u8, tokens: ?u64) std.Io.Writer.Error!void {
    try writer.writeAll(label);
    const count = tokens orelse return writer.writeAll("unknown");
    try writer.print("{d} token{s}", .{ count, core.text.pluralSuffix(count) });
}
