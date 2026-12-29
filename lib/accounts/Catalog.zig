const std = @import("std");

const core = @import("core");
const providers = @import("providers");

const Account = @import("Account.zig");
const json = @import("json.zig");
const json_store = @import("json_store.zig");
const Metadata = @import("Metadata.zig");
const Model = @import("Model.zig");
const Servers = @import("Servers.zig");
const testing = @import("testing.zig");

const Catalog = @This();

const tags_bytes_max = 64;
const models_key = "models";
const base_url_key = "base_url";

gpa: std.mem.Allocator,
io: std.Io,
models_path: []const u8,
metadata_path: []const u8,
lists: [Account.table.len][]Model,
lists_unsaved: std.StaticBitSet(Account.table.len),
metadata: std.EnumArray(Metadata.Provider, Metadata),
metadata_unsaved: std.EnumSet(Metadata.Provider),
servers: std.ArrayList(ServerList),
mutex: std.Io.Mutex,

pub const Scope = enum { local, local_and_saved };

const ServerList = struct {
    name: []u8,
    base_url: []u8,
    levels: std.EnumSet(core.Provider.Effort),
    models: []Model,
    unsaved: bool,

    fn deinit(self: *const ServerList, gpa: std.mem.Allocator) void {
        gpa.free(self.name);
        gpa.free(self.base_url);
        gpa.free(self.models);
    }

    fn owns(self: *const ServerList, name: []const u8) bool {
        const server = Servers.serverOf(name) orelse return false;
        return std.mem.eql(u8, server, self.name) and name.len > server.len + 1;
    }
};

const Encoded = struct {
    name: []const u8,
    served_as: ?[]const u8,
    context_window: ?u64,
    tokens_max: ?u32,
    thinking: []const u8,
    efforts: []const u8,
    efforts_denied: bool,
};

const EncodedEntry = struct {
    name: []const u8,
    type: []const u8,
    tools: bool,
    protocols: []const u8,
    context_window: ?u64,
    tokens_max: ?u32,
    thinking: []const u8,
    efforts: []const u8,
};

const Offered = struct {
    catalog: *const Catalog,
    index: usize,
    server: usize,
    position: usize,

    fn next(self: *Offered) ?Model {
        const catalog = self.catalog;
        const listed = catalog.lists[self.index];
        const group_by_name = switch (Account.table[self.index].model_source) {
            .openrouter => {
                if (self.position == listed.len) return null;
                self.position += 1;
                return listed[self.position - 1];
            },
            .server => {
                while (self.server < catalog.servers.items.len) {
                    const hosted = &catalog.servers.items[self.server];
                    if (self.position < hosted.models.len) {
                        var model = hosted.models[self.position];
                        self.position += 1;
                        model.efforts = hosted.levels;
                        return model;
                    }
                    self.server += 1;
                    self.position = 0;
                }
                return null;
            },
            .messages, .chatgpt, .codex, .responses, .tinker => false,
            .mistral => true,
        };
        while (self.position < listed.len) {
            const start = self.position;
            self.position += 1;
            if (group_by_name) {
                while (self.position < listed.len and
                    listed[self.position].sameName(listed[start].name()))
                    self.position += 1;
            }
            if (catalog.merge(self.index, listed[start..self.position])) |model| return model;
        }
        return null;
    }
};

pub fn init(
    gpa: std.mem.Allocator,
    io: std.Io,
    directories: *const json_store.Directories,
) !Catalog {
    const models_path = try json_store.locate(gpa, directories, .models);
    errdefer gpa.free(models_path);
    const metadata_path = try json_store.locate(gpa, directories, .metadata);
    errdefer gpa.free(metadata_path);

    var catalog: Catalog = .{
        .gpa = gpa,
        .io = io,
        .models_path = models_path,
        .metadata_path = metadata_path,
        .lists = @splat(&.{}),
        .lists_unsaved = .empty,
        .metadata = .initFill(.{ .gpa = gpa, .entries = &.{} }),
        .metadata_unsaved = .empty,
        .servers = .empty,
        .mutex = .init,
    };
    errdefer catalog.freeLists();
    errdefer catalog.freeMetadata();
    try catalog.loadLists(.all);
    try catalog.loadMetadata();
    return catalog;
}

pub fn deinit(self: *Catalog) void {
    self.freeLists();
    for (self.servers.items) |*hosted| hosted.deinit(self.gpa);
    self.servers.deinit(self.gpa);
    self.freeMetadata();
    self.gpa.free(self.models_path);
    self.gpa.free(self.metadata_path);
}

pub fn reload(self: *Catalog) error{OutOfMemory}!void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    try self.loadLists(.all);
    try self.loadMetadata();
}

pub fn configure(self: *Catalog, servers: []const Servers.Server) error{OutOfMemory}!void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    {
        var next: std.ArrayList(ServerList) = try .initCapacity(self.gpa, servers.len);
        defer next.deinit(self.gpa);
        defer for (next.items) |*hosted| hosted.deinit(self.gpa);
        for (servers) |*server| {
            const name = try self.gpa.dupe(u8, server.name);
            errdefer self.gpa.free(name);
            const base_url = try self.gpa.dupe(u8, server.base_url);
            next.appendAssumeCapacity(.{
                .name = name,
                .base_url = base_url,
                .levels = server.levels(),
                .models = &.{},
                .unsaved = false,
            });
        }
        for (next.items) |*hosted| {
            const kept = self.findServer(hosted.name) orelse continue;
            if (!std.mem.eql(u8, kept.base_url, hosted.base_url)) continue;
            hosted.models = kept.models;
            hosted.unsaved = kept.unsaved;
            kept.models = &.{};
        }
        std.mem.swap(std.ArrayList(ServerList), &self.servers, &next);
    }
    try self.loadLists(.servers);
}

pub fn listsServer(self: *Catalog, name: []const u8) bool {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const hosted = self.findServer(name) orelse return false;
    return hosted.models.len > 0;
}

fn findServer(self: *const Catalog, name: []const u8) ?*ServerList {
    for (self.servers.items) |*hosted| {
        if (std.mem.eql(u8, hosted.name, name)) return hosted;
    }
    return null;
}

pub fn isEmpty(self: *Catalog, index: usize) bool {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    var iterator = self.offered(index);
    return iterator.next() == null;
}

pub fn count(self: *Catalog, index: usize, server: ?[]const u8) usize {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    var iterator = self.offered(index);
    var total: usize = 0;
    while (iterator.next()) |*model| {
        if (server) |name| {
            const prefix = Servers.serverOf(model.name()) orelse continue;
            if (!std.mem.eql(u8, prefix, name)) continue;
        }
        total += 1;
    }
    return total;
}

pub fn list(
    self: *Catalog,
    index: usize,
    out: *std.ArrayList(Model),
    gpa: std.mem.Allocator,
) !void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    var iterator = self.offered(index);
    while (iterator.next()) |model| try out.append(gpa, model);
}

pub fn find(self: *Catalog, index: usize, name: []const u8) ?Model {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    var iterator = self.offered(index);
    while (iterator.next()) |model| {
        if (model.sameName(name)) return model;
    }
    return null;
}

pub fn listsAlias(self: *Catalog, index: usize, pair: *const core.Session.Event.ModelServed) bool {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    for (self.lists[index]) |*listed| {
        if (listed.sameName(pair.requested) and listed.serves(pair.served)) return true;
    }
    return false;
}

fn offered(self: *const Catalog, index: usize) Offered {
    return .{ .catalog = self, .index = index, .server = 0, .position = 0 };
}

fn merge(self: *const Catalog, index: usize, group: []const Model) ?Model {
    const row = &Account.table[index];
    const metadata = self.metadata.getPtrConst(row.metadata_provider.?);
    const found = for (group) |*candidate| {
        if (metadata.lookup(candidate)) |entry| break entry;
    } else null;
    var merged = group[0];
    switch (row.model_source) {
        .chatgpt => {},
        .mistral => {
            if (found) |entry| {
                if (!entry.chatWithTools()) return null;
            }
            merged.served_length = null;
        },
        .messages, .codex, .responses, .tinker => if (found) |entry| {
            if (!entry.offers(protocolOf(row))) return null;
        } else if (!describes(&merged)) return null,
        .openrouter, .server => unreachable,
    }
    const entry = found orelse return merged;
    const extra = &entry.model;
    if (merged.context_window == null) merged.context_window = extra.context_window;
    if (merged.tokens_max == null) merged.tokens_max = extra.tokens_max;
    const denies = extra.thinking == .unsupported and merged.efforts.count() != 0;
    if (merged.thinking == .unknown and !denies) merged.thinking = extra.thinking;
    if (merged.takesEffort() and merged.efforts.count() == 0) merged.efforts = extra.efforts;
    return merged;
}

fn describes(model: *const Model) bool {
    return model.context_window != null or model.efforts.count() != 0 or model.thinking != .unknown;
}

fn protocolOf(row: *const Account) Metadata.Protocol {
    return switch (row.dialect) {
        .messages => .messages,
        .responses => .responses,
    };
}

pub fn setAccount(
    self: *Catalog,
    index: usize,
    fetched: []const Model,
    scope: Scope,
) json_store.SaveError!void {
    std.debug.assert(!Account.table[index].hostsServers());
    const models = try self.gpa.dupe(Model, fetched);

    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    self.gpa.free(self.lists[index]);
    self.lists[index] = models;
    self.lists_unsaved.set(index);
    switch (scope) {
        .local => return,
        .local_and_saved => {},
    }
    try self.saveAccount(index);
    self.lists_unsaved.unset(index);
}

pub fn dropAccount(
    self: *Catalog,
    index: usize,
    comptime scope: enum { local, local_and_saved, forget },
) if (scope == .local_and_saved) json_store.SaveError!void else void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    self.gpa.free(self.lists[index]);
    self.lists[index] = &.{};
    switch (scope) {
        .forget => return self.lists_unsaved.unset(index),
        .local => return self.lists_unsaved.set(index),
        .local_and_saved => self.lists_unsaved.set(index),
    }
    try json_store.remove(self.gpa, self.io, &.{
        .path = self.models_path,
        .key = Account.table[index].id,
    });
    self.lists_unsaved.unset(index);
}

pub fn setServer(
    self: *Catalog,
    name: []const u8,
    fetched: []const Model,
    scope: Scope,
) json_store.SaveError!void {
    var named: std.ArrayList(Model) = try .initCapacity(self.gpa, fetched.len);
    errdefer named.deinit(self.gpa);
    for (fetched) |*model| named.appendAssumeCapacity(model.prefixed(name) catch continue);
    const models = try named.toOwnedSlice(self.gpa);

    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const hosted = self.findServer(name).?;
    self.gpa.free(hosted.models);
    hosted.models = models;
    hosted.unsaved = true;
    switch (scope) {
        .local => return,
        .local_and_saved => {},
    }
    try self.saveServer(hosted);
    hosted.unsaved = false;
}

pub fn dropServer(
    self: *Catalog,
    name: []const u8,
    comptime scope: Scope,
) if (scope == .local_and_saved) json_store.SaveError!void else void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const hosted = self.findServer(name).?;
    self.gpa.free(hosted.models);
    hosted.models = &.{};
    hosted.unsaved = true;
    switch (scope) {
        .local => return,
        .local_and_saved => {},
    }
    var id_buffer: [Servers.id_bytes_max]u8 = undefined;
    try json_store.remove(self.gpa, self.io, &.{
        .path = self.models_path,
        .key = Servers.entryId(&id_buffer, hosted.name),
    });
    hosted.unsaved = false;
}

pub fn setMetadata(
    self: *Catalog,
    provider: Metadata.Provider,
    metadata: Metadata,
) json_store.SaveError!void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    self.metadata.getPtr(provider).deinit();
    self.metadata.set(provider, metadata);
    self.metadata_unsaved.insert(provider);
    try self.saveMetadata(provider);
    self.metadata_unsaved.remove(provider);
}

fn freeLists(self: *Catalog) void {
    for (self.lists) |models| self.gpa.free(models);
}

fn freeMetadata(self: *Catalog) void {
    for (&self.metadata.values) |*metadata| metadata.deinit();
}

fn loadLists(self: *Catalog, scope: enum { all, servers }) error{OutOfMemory}!void {
    var opened = json_store.open(self.gpa, self.io, self.models_path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    const file = if (opened) |*store| store else null;
    defer if (file) |store| store.deinit();
    switch (scope) {
        .all => for (&Account.table, 0..) |*row, index| {
            if (self.lists_unsaved.isSet(index) or row.hostsServers()) continue;
            try self.loadList(file, &self.lists[index], &.{ .id = row.id });
        },
        .servers => {},
    }
    for (self.servers.items) |*hosted| {
        if (hosted.unsaved) continue;
        var id_buffer: [Servers.id_bytes_max]u8 = undefined;
        try self.loadList(file, &hosted.models, &.{
            .id = Servers.entryId(&id_buffer, hosted.name),
            .server = hosted,
        });
    }
}

fn loadList(
    self: *Catalog,
    maybe_file: ?*const json_store.File,
    held: *[]Model,
    source: *const struct { id: []const u8, server: ?*const ServerList = null },
) error{OutOfMemory}!void {
    const models: []Model = saved: {
        const file = maybe_file orelse break :saved &.{};
        const entry = (file.checkedEntry(source.id) catch return) orelse break :saved &.{};
        const listed = providers.json.array(entry.getPtr(models_key)) orelse return;
        if (source.server) |server| {
            const url = providers.json.string(entry.getPtr(base_url_key)) orelse return;
            if (std.mem.trimEnd(u8, url, "/").len == 0) return;
            if (!std.mem.eql(u8, server.base_url, url)) break :saved &.{};
        }
        break :saved try json.modelsWithContext(
            self.gpa,
            listed.items,
            ?*const ServerList,
            source.server,
            decodeModel,
        );
    };
    self.gpa.free(held.*);
    held.* = models;
}

fn loadMetadata(self: *Catalog) error{OutOfMemory}!void {
    var file = try json_store.openReadable(self.gpa, self.io, self.metadata_path) orelse return;
    defer file.deinit();
    for (std.enums.values(Metadata.Provider)) |provider| {
        if (self.metadata_unsaved.contains(provider)) continue;
        const entries = try decodeEntries(self.gpa, file.entry(provider.id()));
        const held = self.metadata.getPtr(provider);
        held.deinit();
        held.* = .{ .gpa = self.gpa, .entries = entries };
    }
}

fn decodeEntries(
    gpa: std.mem.Allocator,
    maybe_stored: ?*const std.json.ObjectMap,
) error{OutOfMemory}![]Metadata.Entry {
    const stored = maybe_stored orelse return &.{};
    const listed = providers.json.array(stored.getPtr(models_key)) orelse return &.{};
    var entries: std.ArrayList(Metadata.Entry) = .empty;
    errdefer entries.deinit(gpa);
    for (listed.items) |*value| {
        try entries.append(gpa, decodeEntry(value) orelse continue);
    }
    return entries.toOwnedSlice(gpa);
}

fn saveAccount(self: *Catalog, index: usize) !void {
    var arena: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena.deinit();
    const encoded = try encodeList(arena.allocator(), self.lists[index]);
    try json_store.save(
        self.gpa,
        self.io,
        &.{ .path = self.models_path, .key = Account.table[index].id },
        .{ .models = encoded },
        .{ .overwrite_corrupt = true },
    );
}

fn saveServer(self: *Catalog, hosted: *const ServerList) !void {
    var arena: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena.deinit();
    const encoded = try encodeList(arena.allocator(), hosted.models);
    var id_buffer: [Servers.id_bytes_max]u8 = undefined;
    const id = Servers.entryId(&id_buffer, hosted.name);
    try json_store.save(
        self.gpa,
        self.io,
        &.{ .path = self.models_path, .key = id },
        .{ .models = encoded, .base_url = hosted.base_url },
        .{ .overwrite_corrupt = true },
    );
}

fn saveMetadata(self: *Catalog, provider: Metadata.Provider) !void {
    var arena: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena.deinit();
    const gpa = arena.allocator();
    const entries = self.metadata.get(provider).entries;
    const encoded = try gpa.alloc(EncodedEntry, entries.len);
    for (encoded, entries) |*target, *entry| target.* = try encodeEntry(gpa, entry);
    try json_store.save(
        self.gpa,
        self.io,
        &.{ .path = self.metadata_path, .key = provider.id() },
        .{ .models = encoded },
        .{ .overwrite_corrupt = true },
    );
}

fn encodeList(gpa: std.mem.Allocator, models: []const Model) ![]Encoded {
    const encoded = try gpa.alloc(Encoded, models.len);
    for (encoded, models) |*target, *model| target.* = try encode(gpa, model);
    return encoded;
}

fn encode(gpa: std.mem.Allocator, model: *const Model) !Encoded {
    return .{
        .name = try gpa.dupe(u8, model.name()),
        .served_as = if (model.servedName()) |alias| try gpa.dupe(u8, alias) else null,
        .context_window = model.context_window,
        .tokens_max = model.tokens_max,
        .thinking = @tagName(model.thinking),
        .efforts = try joinTags(gpa, core.Provider.Effort, model.efforts),
        .efforts_denied = model.efforts_denied,
    };
}

fn encodeEntry(gpa: std.mem.Allocator, entry: *const Metadata.Entry) !EncodedEntry {
    const model = &entry.model;
    return .{
        .name = try gpa.dupe(u8, model.name()),
        .type = @tagName(entry.kind),
        .tools = entry.tools,
        .protocols = try joinTags(gpa, Metadata.Protocol, entry.protocols),
        .context_window = model.context_window,
        .tokens_max = model.tokens_max,
        .thinking = @tagName(model.thinking),
        .efforts = try joinTags(gpa, core.Provider.Effort, model.efforts),
    };
}

fn joinTags(gpa: std.mem.Allocator, comptime Tag: type, set: std.EnumSet(Tag)) ![]const u8 {
    var buffer: [tags_bytes_max]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    for (comptime std.enums.values(Tag)) |tag| {
        if (!set.contains(tag)) continue;
        if (writer.end != 0) writer.writeByte(',') catch unreachable;
        writer.writeAll(@tagName(tag)) catch unreachable;
    }
    return gpa.dupe(u8, writer.buffered());
}

fn splitTags(comptime Tag: type, value: ?*const std.json.Value) std.EnumSet(Tag) {
    var set: std.EnumSet(Tag) = .empty;
    var tags = std.mem.splitScalar(u8, providers.json.string(value) orelse return set, ',');
    while (tags.next()) |tag| set.insert(std.meta.stringToEnum(Tag, tag) orelse continue);
    return set;
}

fn decodeModel(value: *const std.json.Value, maybe_server: ?*const ServerList) ?Model {
    const object = providers.json.object(value) orelse return null;
    var model = decodeFacts(object) orelse return null;
    if (providers.json.string(object.getPtr("served_as"))) |served_as|
        model.serveAs(served_as) catch return null;
    if (maybe_server) |server| {
        if (!server.owns(model.name())) return null;
        if (model.servedName()) |alias| {
            if (!server.owns(alias)) return null;
        }
    }
    model.efforts_denied = providers.json.boolean(object.getPtr("efforts_denied")) orelse false;
    return model;
}

fn decodeEntry(value: *const std.json.Value) ?Metadata.Entry {
    const object = providers.json.object(value) orelse return null;
    const kind = providers.json.string(object.getPtr("type")) orelse return null;
    return .{
        .model = decodeFacts(object) orelse return null,
        .kind = std.meta.stringToEnum(Metadata.Kind, kind) orelse return null,
        .tools = providers.json.boolean(object.getPtr("tools")) orelse false,
        .protocols = splitTags(Metadata.Protocol, object.getPtr("protocols")),
    };
}

fn decodeFacts(object: *const std.json.ObjectMap) ?Model {
    const name = providers.json.string(object.getPtr("name")) orelse return null;
    var model = Model.init(name) catch return null;
    model.context_window = json.positive(u64, object.getPtr("context_window"));
    model.tokens_max = json.positive(u32, object.getPtr("tokens_max"));
    if (providers.json.string(object.getPtr("thinking"))) |thinking|
        model.thinking = std.meta.stringToEnum(Model.Thinking, thinking) orelse .unknown;
    model.efforts = splitTags(core.Provider.Effort, object.getPtr("efforts"));
    return model;
}

test "a list makes an account nonempty, and a drop empties it" {
    var rig: TestCatalog = undefined;
    try rig.init(std.testing.allocator);
    defer rig.deinit();
    const catalog = &rig.catalog;

    const kept = [_]Model{vendorModel("kept", 10, .high)};
    try catalog.setAccount(testing.anthropic, &kept, .local_and_saved);
    try std.testing.expect(!catalog.isEmpty(testing.anthropic));
    try catalog.dropAccount(testing.anthropic, .local_and_saved);
    try std.testing.expect(catalog.isEmpty(testing.anthropic));
}

const TestCatalog = struct {
    tmp: std.testing.TmpDir,
    home_buffer: [128]u8,
    catalog: Catalog,

    fn init(self: *TestCatalog, gpa: std.mem.Allocator) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.catalog = try self.open(gpa, std.testing.io);
    }

    fn deinit(self: *TestCatalog) void {
        self.catalog.deinit();
        self.tmp.cleanup();
    }

    fn open(self: *TestCatalog, gpa: std.mem.Allocator, io: std.Io) !Catalog {
        const home = try testing.tmpHome(&self.home_buffer, &self.tmp);
        return Catalog.init(gpa, io, &.{ .working_directory = ".", .home = home });
    }

    fn write(self: *TestCatalog, name: []const u8, data: []const u8) !void {
        const io = std.testing.io;
        try self.tmp.dir.createDirPath(io, ".drinky");
        var path_buffer: [64]u8 = undefined;
        const sub_path = try std.mem.print(&path_buffer, ".drinky/{s}", .{name});
        try self.tmp.dir.writeFile(io, .{ .sub_path = sub_path, .data = data });
    }

    fn reload(self: *TestCatalog, stored_models: []const u8) !void {
        try self.write("models.json", stored_models);
        const reloaded = try self.open(self.catalog.gpa, std.testing.io);
        self.catalog.deinit();
        self.catalog = reloaded;
    }
};

fn vendorModel(name: []const u8, window: ?u64, level: ?core.Provider.Effort) Model {
    var model = Model.init(name) catch unreachable;
    model.context_window = window;
    if (level) |found| model.addEffort(found);
    return model;
}

fn chatEntry(model: Model) Metadata.Entry {
    return .{ .model = model, .kind = .chat, .tools = true, .protocols = .full };
}

fn describe(
    catalog: *Catalog,
    provider: Metadata.Provider,
    entries: []const Metadata.Entry,
) !void {
    const owned = try catalog.gpa.dupe(Metadata.Entry, entries);
    try catalog.setMetadata(provider, .{ .gpa = catalog.gpa, .entries = owned });
}

test "the own list wins every field it states, and the entry fills the rest" {
    var rig: TestCatalog = undefined;
    try rig.init(std.testing.allocator);
    defer rig.deinit();
    const catalog = &rig.catalog;

    const vendor = vendorModel("gpt-5.6-sol", 872_000, .high);
    try catalog.setAccount(testing.openai_codex, &.{vendor}, .local_and_saved);

    var public = Model.init("gpt-5.6-sol") catch unreachable;
    public.context_window = 1_050_000;
    public.tokens_max = 128_000;
    public.thinking = .supported;
    public.addEffort(.low);
    try describe(catalog, .openai_codex, &.{chatEntry(public)});

    const merged = catalog.find(testing.openai_codex, "gpt-5.6-sol").?;
    try std.testing.expectEqual(@as(?u64, 872_000), merged.context_window);
    try std.testing.expectEqual(@as(?u32, 128_000), merged.tokens_max);
    try std.testing.expect(merged.efforts.contains(.high));
    try std.testing.expect(!merged.efforts.contains(.low));
    try std.testing.expectEqual(Model.Thinking.supported, merged.thinking);
}

test "an own list that states no reasoning keeps every level of the entry out" {
    var rig: TestCatalog = undefined;
    try rig.init(std.testing.allocator);
    defer rig.deinit();
    const catalog = &rig.catalog;

    var vendor = vendorModel("claude-haiku-4-5-20251001", 200_000, null);
    vendor.thinking = .unsupported;
    try catalog.setAccount(testing.anthropic, &.{vendor}, .local_and_saved);

    var public = Model.init("claude-haiku-4-5-20251001") catch unreachable;
    public.thinking = .supported;
    public.addEffort(.low);
    public.addEffort(.high);
    try describe(catalog, .anthropic, &.{chatEntry(public)});

    const merged = catalog.find(testing.anthropic, "claude-haiku-4-5-20251001").?;
    try std.testing.expectEqual(Model.Thinking.unsupported, merged.thinking);
    try std.testing.expectEqual(@as(usize, 0), merged.efforts.count());
    for (std.enums.values(core.Provider.Effort)) |level| {
        try std.testing.expect(merged.fold(level) == null);
    }
}

test "an own list that denies the effort control keeps every level of the entry out" {
    var rig: TestCatalog = undefined;
    try rig.init(std.testing.allocator);
    defer rig.deinit();
    const catalog = &rig.catalog;

    var vendor = vendorModel("claude-fable-5", 200_000, null);
    vendor.efforts_denied = true;
    try catalog.setAccount(testing.anthropic, &.{vendor}, .local_and_saved);

    var public = Model.init("claude-fable-5") catch unreachable;
    public.thinking = .supported;
    public.addEffort(.high);
    try describe(catalog, .anthropic, &.{chatEntry(public)});

    const merged = catalog.find(testing.anthropic, "claude-fable-5").?;
    try std.testing.expectEqual(Model.Thinking.supported, merged.thinking);
    try std.testing.expectEqual(@as(usize, 0), merged.efforts.count());
    try std.testing.expect(merged.fold(.high) == null);
}

test "an entry that states no reasoning keeps the levels of the own list" {
    var rig: TestCatalog = undefined;
    try rig.init(std.testing.allocator);
    defer rig.deinit();
    const catalog = &rig.catalog;

    try catalog.setAccount(
        testing.anthropic,
        &.{vendorModel("claude-opus-4-8", 1_000_000, .high)},
        .local_and_saved,
    );

    var public = Model.init("claude-opus-4-8") catch unreachable;
    public.thinking = .unsupported;
    try describe(catalog, .anthropic, &.{chatEntry(public)});

    const merged = catalog.find(testing.anthropic, "claude-opus-4-8").?;
    try std.testing.expectEqual(Model.Thinking.unknown, merged.thinking);
    try std.testing.expect(merged.efforts.contains(.high));
    try std.testing.expectEqual(@as(?core.Provider.Effort, .high), merged.fold(.high));
}

test "a model without an entry is offered only when its own list describes it" {
    const gpa = std.testing.allocator;
    var rig: TestCatalog = undefined;
    try rig.init(gpa);
    defer rig.deinit();
    const catalog = &rig.catalog;

    try catalog.setAccount(testing.openai, &.{
        vendorModel("text-embedding-3-large", null, null),
        vendorModel("gpt-5.6-sol", null, null),
    }, .local_and_saved);
    try std.testing.expect(catalog.isEmpty(testing.openai));

    var public = Model.init("gpt-5.6-sol") catch unreachable;
    public.context_window = 1_050_000;
    public.addEffort(.medium);
    try describe(catalog, .openai, &.{chatEntry(public)});

    try std.testing.expect(!catalog.isEmpty(testing.openai));
    try std.testing.expect(catalog.find(testing.openai, "text-embedding-3-large") == null);

    var listed: std.ArrayList(Model) = .empty;
    defer listed.deinit(gpa);
    try catalog.list(testing.openai, &listed, gpa);
    try std.testing.expectEqual(@as(usize, 1), listed.items.len);
    try std.testing.expectEqualStrings("gpt-5.6-sol", listed.items[0].name());
    try std.testing.expectEqual(@as(?u64, 1_050_000), listed.items[0].context_window);

    try catalog.setAccount(testing.thinkingmachines, &.{
        vendorModel("thinkingmachines/Windowed", 65_536, null),
        vendorModel("thinkingmachines/Unwindowed", null, null),
    }, .local_and_saved);
    const windowed = catalog.find(testing.thinkingmachines, "thinkingmachines/Windowed").?;
    try std.testing.expect(windowed.outputLimitUnknown(&Account.table[testing.thinkingmachines]));
    try std.testing.expect(
        catalog.find(testing.thinkingmachines, "thinkingmachines/Unwindowed") == null,
    );
}

test "an entry matches a model by its exact id or by its served name" {
    var rig: TestCatalog = undefined;
    try rig.init(std.testing.allocator);
    defer rig.deinit();
    const catalog = &rig.catalog;

    var alias = Model.init("grok-4.20") catch unreachable;
    alias.serveAs("grok-4.20-0309-reasoning") catch unreachable;
    try catalog.setAccount(testing.xai, &.{
        alias,
        vendorModel("grok-4.6", null, null),
        vendorModel("grok-4.6-fast", null, null),
    }, .local_and_saved);
    try describe(catalog, .xai, &.{
        chatEntry(vendorModel("grok-4.20-0309-reasoning", 1_000_000, null)),
        chatEntry(vendorModel("grok-4.6", 500_000, .xhigh)),
    });

    try std.testing.expectEqual(
        @as(?u64, 1_000_000),
        catalog.find(testing.xai, "grok-4.20").?.context_window,
    );
    try std.testing.expect(catalog.find(testing.xai, "grok-4.6").?.efforts.contains(.xhigh));
    try std.testing.expect(catalog.find(testing.xai, "grok-4.6-fast") == null);
}

test "an entry that is not a chat model, lacks tools, or lacks the protocol drops its model" {
    var rig: TestCatalog = undefined;
    try rig.init(std.testing.allocator);
    defer rig.deinit();
    const catalog = &rig.catalog;
    const described = vendorModel("described", 200_000, .high);

    var image = chatEntry(described);
    image.kind = .other;
    var toolless = chatEntry(described);
    toolless.tools = false;
    var foreign = chatEntry(described);
    foreign.protocols = .initOne(.responses);
    var matching = chatEntry(described);
    matching.protocols = .initOne(.messages);
    for ([_]struct { entry: Metadata.Entry, offered: bool }{
        .{ .entry = image, .offered = false },
        .{ .entry = toolless, .offered = false },
        .{ .entry = foreign, .offered = false },
        .{ .entry = matching, .offered = true },
    }) |case| {
        try catalog.setAccount(testing.anthropic, &.{described}, .local_and_saved);
        try describe(catalog, .anthropic, &.{case.entry});
        try std.testing.expectEqual(
            case.offered,
            catalog.find(testing.anthropic, "described") != null,
        );
    }
}

test "the entry of one provider never reaches the account of another" {
    var rig: TestCatalog = undefined;
    try rig.init(std.testing.allocator);
    defer rig.deinit();
    const catalog = &rig.catalog;

    try catalog.setAccount(
        testing.anthropic,
        &.{vendorModel("shared-name", null, .high)},
        .local_and_saved,
    );
    try describe(catalog, .openai, &.{chatEntry(vendorModel("shared-name", 1_050_000, null))});

    const merged = catalog.find(testing.anthropic, "shared-name").?;
    try std.testing.expect(merged.context_window == null);
}

test "the OpenRouter account offers its own list without an entry" {
    const gpa = std.testing.allocator;
    var rig: TestCatalog = undefined;
    try rig.init(gpa);
    defer rig.deinit();
    try rig.reload(
        \\{ "openrouter": { "models": [ { "name": "openai/gpt-5.6-sol", "context_window": 10 },
        \\  { "name": "qwen/qwen-new" } ] } }
    );
    const catalog = &rig.catalog;

    var listed: std.ArrayList(Model) = .empty;
    defer listed.deinit(gpa);
    try catalog.list(testing.openrouter, &listed, gpa);
    try std.testing.expectEqual(@as(usize, 2), listed.items.len);
    try std.testing.expectEqualStrings("openai/gpt-5.6-sol", listed.items[0].name());
    try std.testing.expectEqualStrings("qwen/qwen-new", listed.items[1].name());
}

test "a stored model and a stored entry survive a round trip through both files" {
    const gpa = std.testing.allocator;
    var rig: TestCatalog = undefined;
    try rig.init(gpa);
    defer rig.deinit();
    const written = &rig.catalog;

    var model = Model.init("claude-opus-4-8") catch unreachable;
    model.tokens_max = 128_000;
    model.thinking = .supported;
    model.addEffort(.low);
    model.addEffort(.xhigh);
    var alias = Model.init("grok-4.20") catch unreachable;
    alias.context_window = 256_000;
    alias.serveAs("grok-4.20-0309-reasoning") catch unreachable;
    var denied = Model.init("claude-fable-5") catch unreachable;
    denied.context_window = 200_000;
    denied.efforts_denied = true;
    try written.setAccount(testing.anthropic_claude, &.{ model, alias, denied }, .local_and_saved);
    var public = Model.init("claude-opus-4-8") catch unreachable;
    public.context_window = 1_000_000;
    var entry = chatEntry(public);
    entry.protocols = .initOne(.messages);
    try describe(written, .anthropic, &.{entry});

    var read = try rig.open(gpa, std.testing.io);
    defer read.deinit();

    const restored = read.find(testing.anthropic_claude, "claude-opus-4-8").?;
    try std.testing.expectEqual(@as(?u64, 1_000_000), restored.context_window);
    try std.testing.expectEqual(@as(?u32, 128_000), restored.tokens_max);
    try std.testing.expectEqual(Model.Thinking.supported, restored.thinking);
    try std.testing.expect(restored.efforts.contains(.low));
    try std.testing.expect(restored.efforts.contains(.xhigh));
    try std.testing.expect(!restored.efforts.contains(.high));
    try std.testing.expect(restored.servedName() == null);
    try std.testing.expectEqualStrings(
        "grok-4.20-0309-reasoning",
        read.find(testing.anthropic_claude, "grok-4.20").?.servedName().?,
    );
    try std.testing.expect(read.find(testing.anthropic_claude, "claude-fable-5").?.efforts_denied);
    const stored = read.metadata.get(.anthropic).entries[0];
    try std.testing.expectEqual(Metadata.Kind.chat, stored.kind);
    try std.testing.expect(stored.tools);
    try std.testing.expect(stored.protocols.eql(.initOne(.messages)));

    try read.dropAccount(testing.anthropic_claude, .local_and_saved);
    try written.reload();
    try std.testing.expect(written.isEmpty(testing.anthropic_claude));
}

test "a drop of an absent list leaves the file intact and allows a replacement on reload" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var rig: TestCatalog = undefined;
    try rig.init(gpa);
    defer rig.deinit();
    const stored =
        \\{ "openai": { "models": [ { "name": "other", "context_window": 10 } ] } }
    ;
    try rig.write("models.json", stored);
    try rig.catalog.setAccount(testing.anthropic, &.{vendorModel("old", 10, null)}, .local);
    try rig.catalog.dropAccount(testing.anthropic, .local_and_saved);
    try std.testing.expect(rig.catalog.isEmpty(testing.anthropic));
    const data = try rig.tmp.dir.readFileAlloc(io, ".drinky/models.json", gpa, .unlimited);
    defer gpa.free(data);
    try std.testing.expectEqualStrings(stored, data);

    var other = try rig.open(gpa, io);
    defer other.deinit();
    try other.setAccount(testing.anthropic, &.{vendorModel("new", 10, null)}, .local_and_saved);
    try rig.catalog.reload();
    try std.testing.expect(rig.catalog.find(testing.anthropic, "new") != null);
}

test "a saved server list keeps only models whose names and aliases belong to that server" {
    try std.testing.checkAllAllocationFailures(
        core.testing.no_resize_allocator,
        checkSavedServerList,
        .{},
    );
}

fn checkSavedServerList(gpa: std.mem.Allocator) !void {
    var rig: TestCatalog = undefined;
    try rig.init(gpa);
    defer rig.deinit();
    const catalog = &rig.catalog;
    try rig.write("models.json",
        \\{ "server/b": { "base_url": "http://b/v1", "models": [
        \\  { "name": "b/kept" },
        \\  { "name": "a/foreign" },
        \\  { "name": "B/wrong-case" },
        \\  { "name": "bb/other" },
        \\  { "name": "b" },
        \\  { "name": "b/" },
        \\  { "name": "b/foreign-alias", "served_as": "a/alias" },
        \\  { "name": "b/empty-alias", "served_as": "b/" },
        \\  { "name": "b//nested/model", "served_as": "b/author/model" } ] } }
    );
    try catalog.configure(&.{
        .{ .name = "a", .base_url = "http://a/v1" },
        .{ .name = "b", .base_url = "http://b/v1" },
    });
    try std.testing.expect(catalog.find(testing.server, "b/kept") != null);
    try std.testing.expect(catalog.find(testing.server, "a/foreign") == null);

    try catalog.reload();
    var listed: std.ArrayList(Model) = .empty;
    defer listed.deinit(gpa);
    try catalog.list(testing.server, &listed, gpa);
    try std.testing.expectEqual(@as(usize, 2), listed.items.len);
    try std.testing.expectEqualStrings("b/kept", listed.items[0].name());
    try std.testing.expectEqualStrings("b//nested/model", listed.items[1].name());
    try std.testing.expectEqualStrings("b/author/model", listed.items[1].servedName().?);
}

test "a reload drops only the server lists that another catalog removed or moved" {
    var rig: TestCatalog = undefined;
    try rig.init(std.testing.allocator);
    defer rig.deinit();
    const catalog = &rig.catalog;
    const servers = [_]Servers.Server{
        .{ .name = "a", .base_url = "http://a/v1" },
        .{ .name = "b", .base_url = "http://b/v1" },
        .{ .name = "c", .base_url = "http://c/v1" },
    };
    try catalog.configure(&servers);
    for (servers) |server| {
        try catalog.setServer(server.name, &.{try Model.init("old")}, .local_and_saved);
    }
    var other = try rig.open(std.testing.allocator, std.testing.io);
    defer other.deinit();
    try other.configure(&.{ servers[0], .{ .name = "b", .base_url = "http://new/v1" } });
    try other.dropServer("a", .local_and_saved);
    try other.setServer("b", &.{try Model.init("new")}, .local_and_saved);
    try catalog.reload();
    try std.testing.expect(!catalog.listsServer("a"));
    try std.testing.expect(!catalog.listsServer("b"));
    try std.testing.expect(catalog.find(testing.server, "c/old") != null);

    try other.setServer("a", &.{try Model.init("new")}, .local_and_saved);
    try catalog.setServer("b", &.{try Model.init("local")}, .local);
    catalog.dropServer("c", .local);
    try catalog.reload();
    try std.testing.expect(catalog.find(testing.server, "a/new") != null);
    try std.testing.expect(catalog.find(testing.server, "b/local") != null);
    try std.testing.expect(!catalog.listsServer("c"));
}

test "a reload distinguishes a missing file from unreadable lists and keeps local fetches" {
    var rig: TestCatalog = undefined;
    try rig.init(std.testing.allocator);
    defer rig.deinit();
    const catalog = &rig.catalog;
    try catalog.configure(&.{.{ .name = "a", .base_url = "http://a/v1" }});
    const models = [_]Model{vendorModel("saved", 10, null)};
    try catalog.setAccount(testing.openai, &models, .local_and_saved);
    try catalog.setServer("a", &models, .local_and_saved);
    try catalog.setAccount(testing.anthropic, &models, .local);
    for ([_][]const u8{
        "not json",
        "[]",
        \\{"openai":null,"server/a":{"models":[]}}
        ,
        \\{"openai":{},"server/a":{"base_url":"","models":[]}}
        ,
        \\{"openai":{"models":false},"server/a":{"base_url":"http://a/v1"}}
        ,
    }) |data| {
        try rig.write("models.json", data);
        try catalog.reload();
        try std.testing.expect(catalog.find(testing.openai, "saved") != null);
        try std.testing.expect(catalog.find(testing.server, "a/saved") != null);
    }
    const path = ".drinky/models.json";
    try rig.tmp.dir.deleteFile(std.testing.io, path);
    try rig.tmp.dir.createDirPath(std.testing.io, path);
    try catalog.reload();
    try std.testing.expect(catalog.find(testing.openai, "saved") != null);
    try std.testing.expect(catalog.find(testing.server, "a/saved") != null);

    try rig.tmp.dir.deleteTree(std.testing.io, path);
    try catalog.reload();
    try std.testing.expect(catalog.isEmpty(testing.openai));
    try std.testing.expect(catalog.isEmpty(testing.server));
    try std.testing.expect(catalog.find(testing.anthropic, "saved") != null);
}

test "a metadata save keeps the entries that another catalog saved for another provider" {
    const gpa = std.testing.allocator;
    var rig: TestCatalog = undefined;
    try rig.init(gpa);
    defer rig.deinit();
    var other = try rig.open(gpa, std.testing.io);
    defer other.deinit();

    try describe(&rig.catalog, .anthropic, &.{
        chatEntry(vendorModel("claude-opus-4-8", 1_000_000, .high)),
    });
    try describe(&other, .openai, &.{chatEntry(vendorModel("gpt-5.6-sol", 1_050_000, .high))});

    var read = try rig.open(gpa, std.testing.io);
    defer read.deinit();
    try read.setAccount(
        testing.anthropic,
        &.{vendorModel("claude-opus-4-8", null, null)},
        .local_and_saved,
    );
    try read.setAccount(
        testing.openai,
        &.{vendorModel("gpt-5.6-sol", null, null)},
        .local_and_saved,
    );
    try std.testing.expectEqual(
        @as(?u64, 1_000_000),
        read.find(testing.anthropic, "claude-opus-4-8").?.context_window,
    );
    try std.testing.expectEqual(
        @as(?u64, 1_050_000),
        read.find(testing.openai, "gpt-5.6-sol").?.context_window,
    );
}

test "each cache save writes over a corrupt file" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var rig: TestCatalog = undefined;
    try rig.init(gpa);
    defer rig.deinit();
    const catalog = &rig.catalog;
    const llama: Servers.Server = .{ .name = "llama", .base_url = "http://studio:8080/v1" };
    try catalog.configure(&.{llama});

    try rig.write("models.json", "not json");
    try catalog.setServer("llama", &.{try Model.init("qwen4")}, .local_and_saved);
    {
        var read = try rig.open(gpa, io);
        defer read.deinit();
        try read.configure(&.{llama});
        try std.testing.expect(read.find(testing.server, "llama/qwen4") != null);
    }

    try rig.write("models.json", "not json");
    try rig.write("metadata.json", "not json");
    try catalog.setAccount(
        testing.anthropic,
        &.{vendorModel("claude-opus-4-8", null, null)},
        .local_and_saved,
    );
    try describe(catalog, .anthropic, &.{
        chatEntry(vendorModel("claude-opus-4-8", 1_000_000, null)),
    });
    var read = try rig.open(gpa, io);
    defer read.deinit();
    try std.testing.expectEqual(
        @as(?u64, 1_000_000),
        read.find(testing.anthropic, "claude-opus-4-8").?.context_window,
    );
}

test "a reload keeps the entry that a locked file refused and reads the other entries" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var rig: TestCatalog = undefined;
    try rig.init(gpa);
    defer rig.deinit();
    var clock: core.testing.ClockIo = undefined;
    clock.init(gpa);
    defer clock.deinit();
    var catalog = try rig.open(gpa, clock.io());
    defer catalog.deinit();
    try catalog.setAccount(
        testing.anthropic,
        &.{vendorModel("claude-opus-4-8", null, null)},
        .local_and_saved,
    );
    try catalog.setAccount(
        testing.openai,
        &.{vendorModel("gpt-5.6-sol", null, null)},
        .local_and_saved,
    );
    try rig.write("metadata.json",
        \\{ "anthropic": { "models": [ { "name": "claude-opus-4-8", "type": "chat",
        \\    "tools": true, "protocols": "messages", "context_window": 10 } ] },
        \\  "openai": { "models": [ { "name": "gpt-5.6-sol", "type": "chat",
        \\    "tools": true, "protocols": "responses", "context_window": 20 } ] } }
    );

    var held = try rig.tmp.dir.createFile(io, ".drinky/metadata.json.lock", .{
        .lock = .exclusive,
    });
    try std.testing.expectError(error.StoreBusy, describe(&catalog, .anthropic, &.{
        chatEntry(vendorModel("claude-opus-4-8", 1_000_000, null)),
    }));
    try catalog.reload();
    held.close(io);
    try std.testing.expectEqual(
        @as(?u64, 1_000_000),
        catalog.find(testing.anthropic, "claude-opus-4-8").?.context_window,
    );
    try std.testing.expectEqual(
        @as(?u64, 20),
        catalog.find(testing.openai, "gpt-5.6-sol").?.context_window,
    );
}

test "an entry of the old format reads as missing" {
    var rig: TestCatalog = undefined;
    try rig.init(std.testing.allocator);
    defer rig.deinit();
    try rig.write("metadata.json",
        \\{ "anthropic": { "models": [ { "name": "claude-opus-4-8", "context_window": 10,
        \\    "tools": "supported" } ] } }
    );
    try rig.reload(
        \\{ "anthropic": { "models": [ { "name": "claude-opus-4-8" } ] } }
    );
    try std.testing.expect(rig.catalog.find(testing.anthropic, "claude-opus-4-8") == null);
    try std.testing.expectEqual(
        @as(usize, 0),
        rig.catalog.metadata.get(.anthropic).entries.len,
    );
}

test "an entry that rejects its model still drops it after a reload" {
    var rig: TestCatalog = undefined;
    try rig.init(std.testing.allocator);
    defer rig.deinit();
    const described = vendorModel("described", 200_000, .high);
    try rig.catalog.setAccount(testing.anthropic, &.{described}, .local_and_saved);
    var rejected = chatEntry(described);
    rejected.tools = false;
    try describe(&rig.catalog, .anthropic, &.{rejected});

    var reloaded = try rig.open(std.testing.allocator, std.testing.io);
    defer reloaded.deinit();
    try std.testing.expect(reloaded.find(testing.anthropic, "described") == null);
}

test "a reload keeps a list or a drop that a locked cache refused until a write succeeds" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [128]u8 = undefined;
    const home = try testing.tmpHome(&home_buffer, &tmp);

    var clock: core.testing.ClockIo = undefined;
    clock.init(gpa);
    defer clock.deinit();
    var catalog = try init(gpa, clock.io(), &.{ .working_directory = ".", .home = home });
    defer catalog.deinit();
    try tmp.dir.createDirPath(io, ".drinky");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".drinky/models.json",
        .data =
        \\{ "anthropic":
        \\    { "models": [ { "name": "claude-older", "context_window": 10 } ] } }
        ,
    });

    try catalog.configure(&.{.{ .name = "a", .base_url = "http://a/v1" }});
    try catalog.setServer("a", &.{try Model.init("old")}, .local_and_saved);
    var held_models = try tmp.dir.createFile(io, ".drinky/models.json.lock", .{
        .lock = .exclusive,
    });

    const fetched = [_]Model{vendorModel("claude-opus-4-8", 1_000_000, .high)};
    try std.testing.expectError(
        error.StoreBusy,
        catalog.setAccount(testing.anthropic, &fetched, .local_and_saved),
    );
    try catalog.reload();
    try std.testing.expect(catalog.find(testing.anthropic, "claude-opus-4-8") != null);
    try std.testing.expect(catalog.find(testing.anthropic, "claude-older") == null);

    try std.testing.expectError(
        error.StoreBusy,
        catalog.dropAccount(testing.anthropic, .local_and_saved),
    );
    try std.testing.expect(catalog.listsServer("a"));
    try std.testing.expectError(error.StoreBusy, catalog.dropServer("a", .local_and_saved));
    try catalog.reload();
    try std.testing.expect(catalog.isEmpty(testing.anthropic));
    try std.testing.expect(!catalog.listsServer("a"));

    held_models.close(io);
    try catalog.dropAccount(testing.anthropic, .local_and_saved);
    try tmp.dir.writeFile(io, .{
        .sub_path = ".drinky/models.json",
        .data =
        \\{ "anthropic":
        \\    { "models": [ { "name": "claude-newer", "context_window": 10 } ] } }
        ,
    });
    try catalog.reload();
    try std.testing.expect(catalog.find(testing.anthropic, "claude-newer") != null);
}

test "a cached limit that is not a count reads as unstated" {
    var rig: TestCatalog = undefined;
    try rig.init(std.testing.allocator);
    defer rig.deinit();
    try rig.reload(
        \\{ "anthropic": { "models": [
        \\  { "name": "zero", "context_window": 0, "tokens_max": 0, "thinking": "supported" },
        \\  { "name": "negative", "context_window": -1, "tokens_max": -1,
        \\    "thinking": "supported" },
        \\  { "name": "stated", "context_window": 200000, "tokens_max": 64000 } ] } }
    );
    const catalog = &rig.catalog;

    for ([_][]const u8{ "zero", "negative" }) |name| {
        const model = catalog.find(testing.anthropic, name).?;
        try std.testing.expectEqual(@as(?u64, null), model.context_window);
        try std.testing.expectEqual(@as(?u32, null), model.tokens_max);
    }

    const stated = catalog.find(testing.anthropic, "stated").?;
    try std.testing.expectEqual(@as(?u64, 200_000), stated.context_window);
    try std.testing.expectEqual(@as(?u32, 64_000), stated.tokens_max);
}

test "a missing or unreadable cache leaves an empty catalog" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [128]u8 = undefined;
    const home = try testing.tmpHome(&home_buffer, &tmp);

    var missing = try init(gpa, io, &.{ .working_directory = ".", .home = home });
    for (0..Account.table.len) |index| try std.testing.expect(missing.isEmpty(index));
    missing.deinit();

    var directory = try tmp.dir.createDirPathOpen(io, ".drinky", .{});
    directory.close(io);
    try tmp.dir.writeFile(io, .{ .sub_path = ".drinky/models.json", .data = "not json" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".drinky/metadata.json", .data = "[]" });

    var broken = try init(gpa, io, &.{ .working_directory = ".", .home = home });
    defer broken.deinit();
    try std.testing.expect(broken.isEmpty(testing.anthropic));
    try std.testing.expect(broken.isEmpty(testing.openai));
}

test "a server list carries its server name, holds with its base URL, and takes its levels" {
    try std.testing.checkAllAllocationFailures(
        core.testing.no_resize_allocator,
        checkServerConfiguration,
        .{},
    );
}

fn checkServerConfiguration(gpa: std.mem.Allocator) !void {
    var rig: TestCatalog = undefined;
    try rig.init(gpa);
    defer rig.deinit();
    const catalog = &rig.catalog;
    const account = testing.server;
    var words: Servers.Server.Efforts = .initFill(null);
    words.set(.low, "low");
    words.set(.high, "high");
    words.set(.xhigh, "xhigh");
    const llama: Servers.Server = .{
        .name = "llama",
        .base_url = "http://studio:8080/v1",
        .efforts = words,
    };
    const mlx: Servers.Server = .{ .name = "mlx", .base_url = "http://studio:8000/v1" };

    try catalog.configure(&.{ llama, mlx });
    try catalog.setServer("llama", &.{try Model.init("qwen4")}, .local_and_saved);
    try catalog.setServer("mlx", &.{try Model.init("mlx-community/gemma")}, .local_and_saved);
    const listed = catalog.find(account, "llama/qwen4").?;
    try std.testing.expectEqual(core.Provider.Effort.low, listed.fold(.medium).?);
    try std.testing.expectEqual(core.Provider.Effort.xhigh, listed.fold(.max).?);
    const other = catalog.find(account, "mlx/mlx-community/gemma").?;
    try std.testing.expectEqual(core.Provider.Effort.max, other.fold(.max).?);
    try std.testing.expect(catalog.find(account, "qwen4") == null);

    const moved: Servers.Server = .{ .name = "llama", .base_url = "http://studio:9000/v1" };
    try catalog.configure(&.{ moved, mlx });
    try std.testing.expect(catalog.find(account, "llama/qwen4") == null);
    try std.testing.expect(catalog.find(account, "mlx/mlx-community/gemma") != null);
    try catalog.reload();
    try std.testing.expect(catalog.find(account, "llama/qwen4") == null);

    try catalog.configure(&.{llama});
    try std.testing.expect(catalog.find(account, "llama/qwen4") != null);
    try std.testing.expect(catalog.find(account, "mlx/mlx-community/gemma") == null);

    try catalog.dropServer("llama", .local_and_saved);
    try catalog.reload();
    try std.testing.expect(catalog.isEmpty(account));

    try catalog.setServer("llama", &.{try Model.init("local")}, .local);
    try catalog.configure(&.{ mlx, llama });
    var ordered: std.ArrayList(Model) = .empty;
    defer ordered.deinit(gpa);
    try catalog.list(account, &ordered, gpa);
    try std.testing.expectEqual(@as(usize, 2), ordered.items.len);
    try std.testing.expectEqualStrings("mlx/mlx-community/gemma", ordered.items[0].name());
    try std.testing.expectEqualStrings("llama/local", ordered.items[1].name());

    try catalog.configure(&.{});
    try std.testing.expect(catalog.isEmpty(account));
}
