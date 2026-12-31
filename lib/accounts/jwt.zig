const std = @import("std");

const providers = @import("providers");

const testing = @import("testing.zig");

pub fn payload(
    arena: *std.heap.ArenaAllocator,
    token: []const u8,
) error{OutOfMemory}!?*const std.json.ObjectMap {
    var segments = std.mem.splitScalar(u8, token, '.');
    _ = segments.next() orelse return null;
    const encoded = segments.next() orelse return null;
    if (segments.next() == null) return null;

    const length = std.base64.url_safe_no_pad.Decoder.calcSizeForSlice(encoded) catch
        return null;
    const gpa = arena.child_allocator;
    const buffer = try gpa.alloc(u8, length);
    defer gpa.free(buffer);
    std.base64.url_safe_no_pad.Decoder.decode(buffer, encoded) catch return null;
    return providers.json.parseObject(arena.allocator(), buffer);
}

test payload {
    const gpa = std.testing.allocator;
    const token = try testing.fakeJwt(gpa, "{\"sub\":\"user-1\",\"exp\":2000000000}");
    defer gpa.free(token);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const claims = (try payload(&arena, token)).?;
    try std.testing.expectEqualStrings("user-1", claims.get("sub").?.string);
    try std.testing.expectEqual(@as(i64, 2000000000), claims.get("exp").?.integer);

    try std.testing.expect(try payload(&arena, "e30.e30") == null);
    try std.testing.expect(try payload(&arena, "e30.!!!.sig") == null);
    const not_json = try testing.fakeJwt(gpa, "not json");
    defer gpa.free(not_json);
    try std.testing.expect(try payload(&arena, not_json) == null);
    const array = try testing.fakeJwt(gpa, "[]");
    defer gpa.free(array);
    try std.testing.expect(try payload(&arena, array) == null);
}
