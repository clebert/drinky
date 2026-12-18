const std = @import("std");
const application = @import("application");
const format = @import("../format.zig");

const gauge = @import("gauge.zig");
const paint = @import("paint.zig");

pub fn write(
    writer: *std.Io.Writer,
    fields: *paint.Metadata.Fields,
    agent: *const application.ToolAgent,
) std.Io.Writer.Error!void {
    if (agent.context) |context| {
        try writer.writeAll(paint.separator);
        const accent = try gauge.writeContext(writer, &.{ .context = context, .form = .short });
        fields.append(.{ .end = writer.buffered().len, .accent = accent });
    }
    try writer.writeAll(paint.separator ++ "Model: ");
    try format.writeSingleLine(writer, agent.model);
    fields.append(.{ .end = writer.buffered().len });
    try writer.print("{s}Effort: {t}", .{ paint.separator, agent.effort });
    fields.append(.{ .end = writer.buffered().len });
}
