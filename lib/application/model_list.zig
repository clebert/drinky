const std = @import("std");
const accounts = @import("accounts");
const core = @import("core");
const providers = @import("providers");

const Config = @import("Config.zig");
const testing = @import("testing.zig");

pub const Options = struct {
    directories: accounts.json_store.Directories,
    environment: *const std.process.Environ.Map,
    transport: ?providers.Transport = null,
};

const sink_vtable: accounts.Registry.Sink.VTable = .{ .emit = ignore };

fn ignore(_: *anyopaque, _: *const accounts.Registry.Event) void {}

pub fn compose(gpa: std.mem.Allocator, io: std.Io, options: *const Options) ![]u8 {
    var config = try Config.load(gpa, io, &options.directories);
    defer config.deinit(gpa);
    var registry: accounts.Registry = undefined;
    try registry.init(gpa, io, &.{
        .directories = options.directories,
        .environment = options.environment,
        .sink = .{ .ptr = &registry, .vtable = &sink_vtable },
        .servers = config.servers,
        .transport = options.transport,
    });
    defer registry.deinit();
    var list: std.ArrayList(accounts.Model) = .empty;
    defer list.deinit(gpa);
    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    for (&accounts.Account.table, 0..) |*row, account| {
        if (!registry.isAuthenticated(account)) continue;
        list.clearRetainingCapacity();
        try registry.listModels(account, &list, gpa);
        for (list.items) |*model| output.writer.print("{s}/{s}\n", .{ row.id, model.name() }) catch
            return error.OutOfMemory;
    }
    return output.toOwnedSlice();
}

test "model listing names the saved models and starts no request" {
    var tree: testing.Tree = try .init();
    defer tree.deinit();
    try tree.write(".drinky/config.json", "not JSON");
    var rig: accounts.testing.Rig = undefined;
    try rig.init(std.testing.allocator, std.testing.io, &.{
        .home = tree.root,
        .keys = &.{openai_key},
    });
    defer rig.deinit();
    try rig.seed(accounts.testing.openai, &.{"gpt-5.6-sol"});
    try checkComposition(std.testing.allocator, &tree, &rig, "openai/gpt-5.6-sol\n");
}

test "model listing returns every allocation failure and releases every partial allocation" {
    var tree: testing.Tree = try .init();
    defer tree.deinit();
    try tree.write(
        ".drinky/config.json",
        "{\"servers\":{\"llama\":{\"base_url\":\"http://a/v1\"}}}",
    );
    try tree.write(
        ".drinky/models.json",
        "{\"server/llama\":{\"base_url\":\"http://a/v1\"," ++
            "\"models\":[{\"name\":\"llama/qwen4\"}]}}",
    );
    var rig: accounts.testing.Rig = undefined;
    try rig.init(std.testing.allocator, std.testing.io, &.{
        .home = tree.root,
        .keys = &.{ openai_key, .{ "server/llama", "none" } },
    });
    defer rig.deinit();
    try rig.seed(accounts.testing.openai, &.{ "gpt-5.6-sol", "gpt-5.6-luna" });
    try std.testing.checkAllAllocationFailures(
        core.testing.no_resize_allocator,
        checkComposition,
        .{ &tree, &rig, "openai/gpt-5.6-sol\nopenai/gpt-5.6-luna\nserver/llama/qwen4\n" },
    );
}

const openai_key: [2][]const u8 = .{ "openai", "key" };

fn checkComposition(
    gpa: std.mem.Allocator,
    tree: *const testing.Tree,
    rig: *accounts.testing.Rig,
    expected: []const u8,
) !void {
    const list = try compose(gpa, std.testing.io, &.{
        .directories = .{ .working_directory = tree.root, .home = tree.root },
        .environment = &rig.environment,
        .transport = rig.transport.transport(),
    });
    defer gpa.free(list);
    try std.testing.expectEqualStrings(expected, list);
    try std.testing.expectEqual(@as(usize, 0), rig.transport.requests.items.len);
}
