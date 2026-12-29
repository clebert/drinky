const std = @import("std");
const accounts = @import("accounts");
const core = @import("core");
const providers = @import("providers");
const tools = @import("tools");
const Choice = @import("Choice.zig");
const Controller = @import("Controller.zig");
const Record = @import("Record.zig");
const Snapshot = @import("Snapshot.zig");
const State = @import("State.zig");
const Surface = @import("Surface.zig");

pub const frontend_default: @FieldType(Controller.Options, "frontend") = .{
    .instructions = "Use the client interface.",
    .context_warning = core.testing.contextWarning,
    .reference = "## Client interface\n\nClient reference facts.",
};

pub const write_call_stream = callStream("write", null);
pub const describe_call_stream = callStream("describe_drinky", null);

pub fn callStream(comptime name: []const u8, comptime used: ?u64) []const u8 {
    const usage = if (used) |tokens|
        ",\"usage\":{\"input_tokens\":" ++ std.fmt.comptimePrint("{d}", .{tokens}) ++
            ",\"output_tokens\":0}"
    else
        "";
    return "data: {\"type\":\"response.output_item.done\",\"item\":{\"id\":\"fc_1\"," ++
        "\"type\":\"function_call\",\"status\":\"completed\",\"call_id\":\"call_1\"," ++
        "\"name\":\"" ++ name ++ "\",\"arguments\":\"{}\"}}\n\n" ++
        "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"" ++
        usage ++ "}}\n\n";
}

pub const expired_plan_store =
    "{\"openai-codex\":{\"access\":\"access-first\",\"refresh\":\"refresh-first\"," ++
    "\"expires_ms\":0,\"account_id\":\"account-1\"}}";
pub const plan_models_body =
    "{\"models\":[{\"slug\":\"gpt-next\",\"visibility\":\"list\",\"context_window\":400000}]}";
pub const config_resume =
    "{\"request\":{\"delay_ms_initial\":0,\"delay_ms_max\":0},\"session\":{\"resume\":true}}";
pub const config_retain =
    "{\"request\":{\"delay_ms_initial\":0,\"delay_ms_max\":0},\"session\":{\"retain\":true}}";

pub fn refuseRename(
    _: ?*anyopaque,
    _: std.Io.Dir,
    _: []const u8,
    _: std.Io.Dir,
    _: []const u8,
) std.Io.Dir.RenameError!void {
    return error.AccessDenied;
}

pub fn refuseOverwrite(
    userdata: ?*anyopaque,
    source: std.Io.Dir,
    old: []const u8,
    target: std.Io.Dir,
    new: []const u8,
) std.Io.Dir.RenameError!void {
    if (target.access(std.testing.io, new, .{})) {
        return error.AccessDenied;
    } else |err| if (err != error.FileNotFound) return error.AccessDenied;
    return std.testing.io.vtable.dirRename(userdata, source, old, target, new);
}

pub fn refuseCredentialRename(
    userdata: ?*anyopaque,
    source: std.Io.Dir,
    old: []const u8,
    target: std.Io.Dir,
    new: []const u8,
) std.Io.Dir.RenameError!void {
    if (std.mem.endsWith(u8, new, "auth.json")) return error.AccessDenied;
    return std.testing.io.vtable.dirRename(userdata, source, old, target, new);
}

pub fn parameter(text: []const u8, comptime name: []const u8) ![]const u8 {
    const prefix = "&" ++ name ++ "=";
    const start = (std.mem.find(u8, text, prefix) orelse return error.TestExpectedParameter) +
        prefix.len;
    return text[start .. std.mem.findScalarPos(u8, text, start, '&') orelse text.len];
}

pub fn expectContains(text: []const u8, needle: []const u8) !void {
    if (std.mem.find(u8, text, needle) != null) return;
    std.debug.print("the text holds no \"{s}\":\n{s}\n", .{ needle, text });
    return error.TestExpectedNeedle;
}

pub fn expectUsers(records: []const Record, expected: []const []const u8) !void {
    var count: usize = 0;
    for (records) |*record| {
        const text = switch (record.content) {
            .user => |list| list.items,
            .user_note, .thinking, .model, .tool_result, .event, .authorization => continue,
        };
        try std.testing.expect(count < expected.len);
        try std.testing.expectEqualStrings(expected[count], text);
        count += 1;
    }
    try std.testing.expectEqual(expected.len, count);
}

pub fn eventOf(
    records: []const Record,
    comptime tag: std.meta.Tag(Record.Event),
) ?@FieldType(Record.Event, @tagName(tag)) {
    for (records) |*record| {
        const event = switch (record.content) {
            .event => |event| event,
            .user, .user_note, .thinking, .model, .tool_result, .authorization => continue,
        };
        if (event == tag) return @field(event, @tagName(tag));
    }
    return null;
}

pub const Tree = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    paths: std.ArrayList([]u8),

    pub fn init() !Tree {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        return .{ .tmp = tmp, .root = root, .paths = .empty };
    }

    pub fn deinit(self: *Tree) void {
        for (self.paths.items) |path_item| std.testing.allocator.free(path_item);
        self.paths.deinit(std.testing.allocator);
        std.testing.allocator.free(self.root);
        self.tmp.cleanup();
    }

    pub fn path(self: *Tree, sub_path: []const u8) ![]const u8 {
        const gpa = std.testing.allocator;
        const joined = try std.Io.Dir.path.join(gpa, &.{ self.root, sub_path });
        errdefer gpa.free(joined);
        try self.paths.append(gpa, joined);
        return joined;
    }

    pub fn directory(self: *Tree, sub_path: []const u8) !void {
        try self.tmp.dir.createDirPath(std.testing.io, sub_path);
    }

    pub fn write(self: *Tree, sub_path: []const u8, data: []const u8) !void {
        if (std.Io.Dir.path.dirname(sub_path)) |parent| try self.directory(parent);
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = sub_path, .data = data });
    }

    pub fn skill(
        self: *Tree,
        parent: []const u8,
        options: *const struct { name: []const u8, description: []const u8 },
    ) !void {
        var path_buffer: [256]u8 = undefined;
        const sub_path = try std.mem.print(&path_buffer, "{s}/SKILL.md", .{parent});
        var source_buffer: [512]u8 = undefined;
        const source = try std.mem.print(
            &source_buffer,
            "---\nname: {s}\ndescription: {s}\n---\nFollow this skill.\n",
            .{ options.name, options.description },
        );
        try self.write(sub_path, source);
    }

    pub fn link(
        self: *Tree,
        target: []const u8,
        sub_path: []const u8,
        flags: std.Io.Dir.SymLinkFlags,
    ) !void {
        self.tmp.dir.symLink(std.testing.io, target, sub_path, flags) catch |err| switch (err) {
            error.AccessDenied,
            error.PermissionDenied,
            error.ReadOnlyFileSystem,
            => return error.SkipZigTest,
            else => return err,
        };
    }
};

pub const Rig = struct {
    tree: Tree,
    environment: std.process.Environ.Map,
    transport: providers.testing.FakeTransport,
    browser: accounts.testing.FakeBrowser,
    loopback: accounts.testing.FakeLoopback,
    allocator: std.mem.Allocator,
    controller: *Controller.Handle,
    events: std.ArrayList(Controller.Event),
    taken: usize,
    mail: std.Io.Queue(Controller.Mail),
    mail_buffer: [256]Controller.Mail = undefined,
    turn_end_release: ?*std.Io.Event,
    created: Controller.Options = undefined,

    const sink_vtable: Controller.Sink.VTable = .{ .emit = emit };
    const mailbox_vtable: Controller.Mailbox.VTable = .{ .post = post };

    pub const Options = struct {
        allocator: std.mem.Allocator = std.testing.allocator,
        io: std.Io = std.testing.io,
        startup: Controller.Startup = .session,
        frontend: @FieldType(Controller.Options, "frontend") = frontend_default,
        replies: []const providers.testing.FakeTransport.Reply = &.{},
        transport: ?providers.Transport = null,
        config: []const u8 = "{\"request\":{\"delay_ms_initial\":0,\"delay_ms_max\":0}}",
        authenticated: bool = true,
        selected_account: usize = accounts.testing.openai,
        store: ?[]const u8 = null,
        keys: []const [2][]const u8 = &.{},
        models: []const struct { account: usize, names: []const []const u8 } = &.{.{
            .account = accounts.testing.openai,
            .names = &.{"gpt-5.6-sol"},
        }},
        remembered: []const struct { account: usize, name: []const u8 } = &.{},
        files: []const [2][]const u8 = &.{},
        working_directory: ?[]const u8 = null,
        saving: @FieldType(Controller.Options, "saving") = .unresumable,
        turn_end_release: ?*std.Io.Event = null,
    };

    pub fn init(self: *Rig, options: *const Options) !void {
        try self.prepare(options);
        errdefer self.deinitWith(null);
        self.controller = try Controller.Handle.create(self.allocator, options.io, &self.created);
    }

    pub fn expectStartupRefusal(
        options: *const Options,
        expected: Controller.StartupRefusal,
    ) !void {
        var rig: Rig = undefined;
        try rig.prepare(options);
        const result = Controller.Handle.create(rig.allocator, options.io, &rig.created);
        defer rig.deinitWith(result catch null);
        try std.testing.expectError(error.StartupRefused, result);
        try std.testing.expectEqual(1, rig.events.items.len);
        try std.testing.expectEqualDeep(expected, rig.events.items[0].startup_refused);
        try std.testing.expectEqual(0, rig.transport.requests.items.len);
    }

    fn prepare(self: *Rig, options: *const Options) !void {
        const gpa = std.testing.allocator;
        const io = std.testing.io;
        self.allocator = options.allocator;
        self.events = .empty;
        self.taken = 0;
        self.tree = try .init();
        errdefer self.tree.deinit();
        try self.tree.write(".git/HEAD", "ref: refs/heads/main\n");
        try self.tree.write(".drinky/config.json", options.config);
        if (options.store) |store| try self.tree.write(".drinky/auth.json", store);
        if (options.authenticated) {
            const key = [_][2][]const u8{.{ "openai", "key" }};
            try accounts.testing.saveKeys(gpa, io, self.tree.root, &key);
        }
        try accounts.testing.saveKeys(gpa, io, self.tree.root, options.keys);
        for (options.files) |file| try self.tree.write(file[0], file[1]);
        self.environment = .init(gpa);
        errdefer self.environment.deinit();
        var catalog: accounts.testing.Rig = undefined;
        try catalog.init(gpa, io, &.{ .home = self.tree.root });
        defer catalog.deinit();
        var remembered: std.json.ObjectMap = .empty;
        defer remembered.deinit(gpa);
        for (options.models) |models| {
            try catalog.seed(models.account, models.names);
            if (models.names.len == 0) continue;
            try remembered.put(gpa, accounts.Account.table[models.account].id, .{
                .string = models.names[0],
            });
        }
        for (options.remembered) |entry| try remembered.put(
            gpa,
            accounts.Account.table[entry.account].id,
            .{ .string = entry.name },
        );
        const selected_id = accounts.Account.table[options.selected_account].id;
        const data = try gpa.print(
            "{{{f}:{{\"account\":\"{s}\",\"models\":{f},\"effort\":\"high\"}}}}",
            .{
                std.json.fmt(self.tree.root, .{}),
                selected_id,
                std.json.fmt(std.json.Value{ .object = remembered }, .{}),
            },
        );
        defer gpa.free(data);
        try self.tree.write(".drinky/state.json", data);
        self.transport = .{ .gpa = gpa, .replies = options.replies };
        errdefer self.transport.deinit();
        self.browser = .{};
        self.loopback = .{ .io = io };
        self.mail = .init(&self.mail_buffer);
        self.turn_end_release = options.turn_end_release;
        const working_directory = if (options.working_directory) |sub_path|
            try self.tree.path(sub_path)
        else
            self.tree.root;
        self.created = .{
            .directories = .{ .working_directory = working_directory, .home = self.tree.root },
            .environment = &self.environment,
            .startup = options.startup,
            .frontend = options.frontend,
            .transport = options.transport orelse self.transport.transport(),
            .browser = self.browser.browser(),
            .loopback = self.loopback.loopback(),
            .sink = .{ .ptr = self, .vtable = &sink_vtable },
            .mailbox = .{ .ptr = self, .vtable = &mailbox_vtable },
            .saving = options.saving,
        };
    }
    pub fn restart(self: *Rig, saving: @FieldType(Controller.Options, "saving")) !void {
        self.destroyController(self.controller);
        self.mail = .init(&self.mail_buffer);
        self.created.saving = saving;
        const io = std.testing.io;
        self.controller = try Controller.Handle.create(self.allocator, io, &self.created);
    }
    pub fn deinit(self: *Rig) void {
        self.deinitWith(self.controller);
    }
    fn deinitWith(self: *Rig, controller: ?*Controller.Handle) void {
        self.destroyController(controller);
        self.events.deinit(std.testing.allocator);
        self.transport.deinit();
        self.environment.deinit();
        self.tree.deinit();
    }
    fn destroyController(self: *Rig, controller: ?*Controller.Handle) void {
        self.mail.close(std.testing.io);
        if (controller) |handle| handle.destroy();
        self.drainMail();
        self.skip();
    }
    fn drainMail(self: *Rig) void {
        var buffer: [16]Controller.Mail = undefined;
        while (true) {
            const count = self.mail.get(std.testing.io, &buffer, 0) catch break;
            if (count == 0) break;
            for (buffer[0..count]) |*mail| mail.deinit(self.allocator);
        }
    }
    fn emit(ptr: *anyopaque, event: *const Controller.Event) void {
        const self: *Rig = @ptrCast(@alignCast(ptr));
        const copy = event.dupe(std.testing.allocator) catch unreachable;
        self.events.append(std.testing.allocator, copy) catch unreachable;
    }
    fn post(ptr: *anyopaque, mail: Controller.Mail) void {
        const self: *Rig = @ptrCast(@alignCast(ptr));
        const ended = mail == .session and mail.session == .turn_ended;
        self.mail.putOneUncancelable(std.testing.io, mail) catch return mail.deinit(self.allocator);
        if (ended) {
            if (self.turn_end_release) |event| event.waitUncancelable(std.testing.io);
        }
    }
    pub fn send(self: *Rig, command: *const Controller.Command) Controller.Response {
        return self.controller.submit(command);
    }
    pub fn state(self: *Rig, work: std.meta.Tag(State.Work)) !State {
        for (0..4096) |_| {
            const event = try self.next();
            if (event == .state and event.state.work == work) return event.state;
            event.deinit(std.testing.allocator);
        }
        return error.TestExpectedState;
    }
    pub fn eventOf(self: *Rig, tag: std.meta.Tag(Controller.Event)) !Controller.Event {
        for (0..4096) |_| {
            const value = try self.next();
            if (value == tag) return value;
            value.deinit(std.testing.allocator);
        }
        return error.TestExpectedEvent;
    }
    pub fn next(self: *Rig) !Controller.Event {
        for (0..4096) |_| {
            if (self.taken < self.events.items.len) {
                defer self.taken += 1;
                return self.events.items[self.taken];
            }
            try self.pump();
        }
        return error.TestExpectedEvent;
    }
    pub fn pump(self: *Rig) !void {
        const mail = try core.timeout.run(std.testing.io, 5_000, take, .{self}, release);
        self.controller.receive(mail);
    }
    fn receivePosted(self: *Rig) void {
        var buffer: [1]Controller.Mail = undefined;
        for (0..self.mail_buffer.len) |_| {
            const count = self.mail.get(std.testing.io, &buffer, 0) catch return;
            if (count == 0) return;
            self.controller.receive(buffer[0]);
        }
    }
    fn take(self: *Rig) (std.Io.Cancelable || std.Io.QueueClosedError)!Controller.Mail {
        return self.mail.getOne(std.testing.io);
    }
    fn release(mail: *const Controller.Mail, context: *const struct { *Rig }) void {
        mail.deinit(context[0].allocator);
    }
    pub fn skip(self: *Rig) void {
        for (self.events.items[self.taken..]) |*event| event.deinit(std.testing.allocator);
        self.events.clearRetainingCapacity();
        self.taken = 0;
    }
    pub fn turnEnd(self: *Rig) !Controller.Event.TurnEnd {
        for (0..4096) |_| {
            const event = try self.next();
            if (event == .turn_ended) return event.turn_ended;
            event.deinit(std.testing.allocator);
        }
        return error.TestExpectedTurnEnd;
    }
    pub fn expectTurn(self: *Rig, outcome: std.meta.Tag(core.Session.Outcome)) !void {
        const ended = try self.turnEnd();
        defer ended.outcome.deinit(std.testing.allocator);
        defer std.testing.allocator.free(ended.answer);
        try std.testing.expectEqual(outcome, std.meta.activeTag(ended.outcome));
    }
    pub fn authorizationUrl(self: *Rig) ![]u8 {
        for (0..4096) |_| {
            const event = try self.next();
            defer event.deinit(std.testing.allocator);
            if (event != .append_record or event.append_record.content != .authorization) continue;
            return std.testing.allocator.dupe(u8, event.append_record.content.authorization.url);
        }
        return error.TestExpectedAuthorization;
    }
    pub fn callbackUrl(self: *Rig) ![]u8 {
        const url = try self.authorizationUrl();
        defer std.testing.allocator.free(url);
        return std.testing.allocator.print(
            "http://localhost:53692/callback?code=abc&state={s}",
            .{try parameter(url, "state")},
        );
    }

    pub fn snapshot(self: *Rig) !Snapshot {
        self.receivePosted();
        self.skip();
        try std.testing.expect(self.send(&.snapshot).accepted());
        while (self.taken < self.events.items.len) {
            const event = self.events.items[self.taken];
            self.taken += 1;
            if (event == .snapshot) return event.snapshot;
            event.deinit(std.testing.allocator);
        }
        return error.TestExpectedSnapshot;
    }
};

pub const StreamTransport = struct {
    prefix: []const u8,
    tail: []const u8,
    reader: std.Io.Reader = undefined,
    storage: [4096]u8 = undefined,
    tail_index: usize = 0,
    reached: std.Io.Event = .unset,
    released: std.Io.Event = .unset,

    const vtable: providers.Transport.VTable = .{ .open = open, .close = close };
    const reader_vtable: std.Io.Reader.VTable = .{ .stream = stream };
    pub fn transport(self: *StreamTransport) providers.Transport {
        return .{ .ptr = self, .vtable = &vtable };
    }
    fn open(
        ptr: *anyopaque,
        _: *const providers.Transport.Request,
    ) providers.Transport.Error!providers.Transport.Reply {
        const self: *StreamTransport = @ptrCast(@alignCast(ptr));
        self.tail_index = 0;
        @memcpy(self.storage[0..self.prefix.len], self.prefix);
        self.reader = .{
            .vtable = &reader_vtable,
            .buffer = &self.storage,
            .seek = 0,
            .end = self.prefix.len,
        };
        return .{ .status = .ok, .headers = &.{}, .body = &self.reader };
    }
    fn close(_: *anyopaque) void {}
    fn stream(
        reader: *std.Io.Reader,
        writer: *std.Io.Writer,
        limit: std.Io.Limit,
    ) std.Io.Reader.StreamError!usize {
        const self: *StreamTransport = @fieldParentPtr("reader", reader);
        self.reached.set(std.testing.io);
        self.released.waitUncancelable(std.testing.io);
        if (self.tail_index == self.tail.len) return error.EndOfStream;
        const count = try writer.write(limit.sliceConst(self.tail[self.tail_index..]));
        self.tail_index += count;
        return count;
    }
};

pub const Reduction = struct {
    surface: Surface,
    events: std.ArrayList(Controller.Event) = .empty,
    published: State,

    const tool_registry: tools.Registry = .{
        .host = .{ .io = std.testing.io, .executable = "/drinky" },
    };
    const vtable: Controller.Sink.VTable = .{ .emit = publish };
    const changes_vtable: Controller.Sink.VTable = .{ .emit = emit };

    pub fn init(self: *Reduction, gpa: std.mem.Allocator, choice: Choice) void {
        self.* = .{
            .surface = .init(
                gpa,
                std.testing.io,
                .{ .ptr = self, .vtable = &vtable },
                &tool_registry,
                choice,
            ),
            .published = .{ .choice = choice },
        };
    }

    pub fn deinit(self: *Reduction) void {
        self.clear();
        self.events.deinit(std.testing.allocator);
        self.surface.deinit();
    }

    pub fn clear(self: *Reduction) void {
        for (self.events.items) |*event| event.deinit(std.testing.allocator);
        self.events.clearRetainingCapacity();
    }

    pub fn start(self: *Reduction, text: []const u8) !void {
        try self.surface.appendUser(text);
        self.surface.beginTurn();
        self.flush();
    }

    pub fn apply(
        self: *Reduction,
        event: *const core.Session.Event,
        time: Surface.Time,
    ) error{OutOfMemory}!?core.Session.Outcome {
        const outcome = try self.surface.apply(event, time);
        self.flush();
        return outcome;
    }

    pub fn flush(self: *Reduction) void {
        const value: State = .{
            .work = if (self.surface.turn == null)
                .idle
            else
                .{ .turn = .{ .operation = 1, .waiting = 0 } },
            .choice = self.surface.choice,
        };
        const unchanged = std.meta.eql(self.published.work, value.work) and
            self.published.choice.eql(&value.choice);
        self.published = value;
        const sink: Controller.Sink = .{ .ptr = self, .vtable = &changes_vtable };
        self.surface.flush(sink, if (unchanged) null else &value);
    }

    fn publish(ptr: *anyopaque, event: *const Controller.Event) void {
        const self: *Reduction = @ptrCast(@alignCast(ptr));
        self.flush();
        emit(ptr, event);
    }

    fn emit(ptr: *anyopaque, event: *const Controller.Event) void {
        const self: *Reduction = @ptrCast(@alignCast(ptr));
        const copy = event.dupe(std.testing.allocator) catch unreachable;
        self.events.append(std.testing.allocator, copy) catch unreachable;
    }
};
