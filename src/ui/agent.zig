const std = @import("std");
const application = @import("application");
const format = @import("../format.zig");

const paint = @import("paint.zig");

pub fn write(
    writer: *std.Io.Writer,
    agent: *const application.ToolAgent,
) std.Io.Writer.Error![2]paint.Metadata.Field {
    try writer.writeAll(paint.separator ++ "Model: ");
    try format.writeSingleLine(writer, agent.model);
    const model_end = writer.buffered().len;
    try writer.print("{s}Effort: {t}", .{ paint.separator, agent.effort });
    return .{ .{ .end = model_end }, .{ .end = writer.buffered().len } };
}
