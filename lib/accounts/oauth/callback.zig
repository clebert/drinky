const std = @import("std");

const core = @import("core");

const callback_timeout_ms = 5 * std.time.ms_per_min;
const request_line_timeout_ms = std.time.ms_per_s;
const request_bytes_max = 8 * 1024;
const request_frame_bytes = "GET ".len + " HTTP/1.1\r\n".len;
const response_page = "Drinky received the authorization. Close this tab.";

pub const paste_bytes_max = request_bytes_max - request_frame_bytes;

pub const Expected = struct {
    state: []const u8,
    registration: ?struct {
        uri: []const u8,
        client_id: ?[]const u8 = null,
    } = null,
};

pub const Redirect = struct {
    code: []const u8,
    state: ?[]const u8 = null,
    client_id: ?[]const u8 = null,

    fn dupe(self: *const Redirect, gpa: std.mem.Allocator) error{OutOfMemory}!Redirect {
        var copy: Redirect = .{ .code = try gpa.dupe(u8, self.code) };
        errdefer copy.deinit(gpa);
        if (self.state) |state| copy.state = try gpa.dupe(u8, state);
        if (self.client_id) |id| copy.client_id = try gpa.dupe(u8, id);
        return copy;
    }

    pub fn deinit(self: *const Redirect, gpa: std.mem.Allocator) void {
        if (self.client_id) |id| gpa.free(id);
        if (self.state) |state| gpa.free(state);
        gpa.free(self.code);
    }
};

pub const Loopback = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const ReceiveError = std.Io.net.Server.AcceptError || error{
        Canceled,
        OutOfMemory,
        AuthorizationFailed,
        CallbackTimeout,
        CallbackTimeoutUnavailable,
        CallbackRequestTooLarge,
    };

    pub const ReplayError = std.Io.net.IpAddress.ConnectError || std.Io.Writer.Error;

    pub const VTable = struct {
        listen: *const fn (ptr: *anyopaque, port: u16) std.Io.net.IpAddress.ListenError!void,
        receive: *const fn (
            ptr: *anyopaque,
            gpa: std.mem.Allocator,
            expected: *const Expected,
        ) ReceiveError!Redirect,
        close: *const fn (ptr: *anyopaque) void,
        replay: *const fn (ptr: *anyopaque, port: u16, line: []const u8) ReplayError!void,
    };

    pub fn listen(self: Loopback, port: u16) std.Io.net.IpAddress.ListenError!void {
        return self.vtable.listen(self.ptr, port);
    }

    pub fn receive(
        self: Loopback,
        gpa: std.mem.Allocator,
        expected: *const Expected,
    ) ReceiveError!Redirect {
        return self.vtable.receive(self.ptr, gpa, expected);
    }

    pub fn close(self: Loopback) void {
        self.vtable.close(self.ptr);
    }

    pub fn replay(self: Loopback, port: u16, line: []const u8) ReplayError!void {
        return self.vtable.replay(self.ptr, port, line);
    }
};

pub const Socket = struct {
    io: std.Io,
    server: ?std.Io.net.Server = null,
    stream: ?std.Io.net.Stream = null,

    const loopback_vtable: Loopback.VTable = .{
        .listen = listenOn,
        .receive = receiveOn,
        .close = closeOn,
        .replay = replayTo,
    };

    const connections_vtable: Connections.VTable = .{
        .accept = accept,
        .readRequestLine = readRequestLine,
        .respondAuthorized = respondAuthorized,
        .hangUp = hangUp,
    };

    pub fn loopback(self: *Socket) Loopback {
        return .{ .ptr = self, .vtable = &loopback_vtable };
    }

    fn of(ptr: *anyopaque) *Socket {
        return @ptrCast(@alignCast(ptr));
    }

    fn listenOn(ptr: *anyopaque, port: u16) std.Io.net.IpAddress.ListenError!void {
        const self = of(ptr);
        std.debug.assert(self.server == null);
        var address: std.Io.net.IpAddress = .{ .ip4 = .loopback(port) };
        self.server = try address.listen(self.io, .{ .reuse_address = true });
    }

    fn receiveOn(
        ptr: *anyopaque,
        gpa: std.mem.Allocator,
        expected: *const Expected,
    ) Loopback.ReceiveError!Redirect {
        const self = of(ptr);
        std.debug.assert(self.server != null);
        const connections: Connections = .{ .ptr = self, .vtable = &connections_vtable };
        return awaitRedirect(gpa, self.io, connections, expected);
    }

    fn closeOn(ptr: *anyopaque) void {
        const self = of(ptr);
        if (self.server) |*server| server.deinit(self.io);
        self.server = null;
    }

    fn replayTo(ptr: *anyopaque, port: u16, line: []const u8) Loopback.ReplayError!void {
        const self = of(ptr);
        var address: std.Io.net.IpAddress = .{ .ip4 = .loopback(port) };
        const stream = try address.connect(self.io, .{ .mode = .stream, .protocol = .tcp });
        defer stream.close(self.io);
        var writer = stream.writer(self.io, &.{});
        var request = [_][]const u8{ "GET ", line, " HTTP/1.1\r\n\r\n" };
        writer.interface.writeVecAll(&request) catch return switch (writer.err.?) {
            error.Canceled => error.Canceled,
            else => error.WriteFailed,
        };
    }

    fn accept(ptr: *anyopaque) std.Io.net.Server.AcceptError!void {
        const self = of(ptr);
        self.stream = try self.server.?.accept(self.io);
    }

    fn readRequestLine(
        ptr: *anyopaque,
        buffer: *[request_bytes_max]u8,
    ) Connections.ReadError![]const u8 {
        const self = of(ptr);
        var reader = self.stream.?.reader(self.io, buffer);
        return takeRequestLine(&reader.interface);
    }

    fn respondAuthorized(ptr: *anyopaque) std.Io.Writer.Error!void {
        const self = of(ptr);
        var write_buffer: [512]u8 = undefined;
        var writer = self.stream.?.writer(self.io, &write_buffer);
        try writer.interface.print(
            "HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\n" ++
                "Content-Length: {d}\r\nConnection: close\r\n\r\n{s}",
            .{ response_page.len, response_page },
        );
        try writer.interface.flush();
    }

    fn hangUp(ptr: *anyopaque) void {
        const self = of(ptr);
        self.stream.?.close(self.io);
        self.stream = null;
    }
};

const Connections = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    const VTable = struct {
        accept: *const fn (ptr: *anyopaque) std.Io.net.Server.AcceptError!void,
        readRequestLine: *const fn (
            ptr: *anyopaque,
            buffer: *[request_bytes_max]u8,
        ) ReadError![]const u8,
        respondAuthorized: *const fn (ptr: *anyopaque) std.Io.Writer.Error!void,
        hangUp: *const fn (ptr: *anyopaque) void,
    };

    const ReadError = std.Io.Reader.DelimiterError || error{ StrayProtocol, Canceled };

    fn accept(self: Connections) std.Io.net.Server.AcceptError!void {
        return self.vtable.accept(self.ptr);
    }

    fn readRequestLine(self: Connections, buffer: *[request_bytes_max]u8) ReadError![]const u8 {
        return self.vtable.readRequestLine(self.ptr, buffer);
    }

    fn respondAuthorized(self: Connections) std.Io.Writer.Error!void {
        return self.vtable.respondAuthorized(self.ptr);
    }

    fn hangUp(self: Connections) void {
        self.vtable.hangUp(self.ptr);
    }
};

const Query = struct {
    request_line: []const u8,
    needle: []const u8,
};

const RegistrationRequest = struct {
    target: []const u8,
    uri: []const u8,
    state: []const u8,
};

const RegistrationFields = struct {
    code: ?[]const u8 = null,
    client_id: ?[]const u8 = null,
    has_outcome: bool = false,
    invalid: bool,
};

pub fn holdsRegistrationRedirect(request: *const RegistrationRequest) bool {
    if (!fitsRequestLine(request.target)) return false;
    var buffer: [request_bytes_max]u8 = undefined;
    const fields = registrationFields(&buffer, request) orelse return false;
    return fields.has_outcome;
}

pub fn holdsStateRedirect(line: []const u8) bool {
    if (!fitsRequestLine(line)) return false;
    if (std.mem.find(u8, line, "error=") != null) return true;
    return std.mem.find(u8, line, "code=") != null and
        std.mem.find(u8, line, "state=") != null;
}

fn fitsRequestLine(line: []const u8) bool {
    if (line.len == 0 or line.len > paste_bytes_max) return false;
    for (line) |byte| if (byte <= ' ' or byte == 0x7f) return false;
    return true;
}

fn awaitRedirect(
    gpa: std.mem.Allocator,
    io: std.Io,
    connections: Connections,
    expected: *const Expected,
) Loopback.ReceiveError!Redirect {
    return core.timeout.run(
        io,
        callback_timeout_ms,
        acceptRedirect,
        .{ gpa, io, connections, expected },
        releaseRedirect,
    ) catch |err| switch (err) {
        error.Timeout => return error.CallbackTimeout,
        error.ConcurrencyUnavailable => return error.CallbackTimeoutUnavailable,
        error.StreamTooLong => return error.CallbackRequestTooLarge,
        else => |other| return other,
    };
}

fn acceptRedirect(
    gpa: std.mem.Allocator,
    io: std.Io,
    connections: Connections,
    expected: *const Expected,
) (std.Io.net.Server.AcceptError || error{
    OutOfMemory,
    AuthorizationFailed,
    StreamTooLong,
    ConcurrencyUnavailable,
})!Redirect {
    var request_buffer: [request_bytes_max]u8 = undefined;
    while (true) {
        try connections.accept();
        defer connections.hangUp();

        const request_line = core.timeout.run(
            io,
            request_line_timeout_ms,
            Connections.readRequestLine,
            .{ connections, &request_buffer },
            null,
        ) catch |err| switch (err) {
            error.EndOfStream, error.ReadFailed, error.StrayProtocol, error.Timeout => continue,
            error.StreamTooLong => {
                if (expected.registration != null) continue;
                return error.StreamTooLong;
            },
            else => |other| return other,
        };
        const redirect = try redirectOf(gpa, &.{
            .request_line = request_line,
            .expected = expected,
        }) orelse continue;
        connections.respondAuthorized() catch {};
        return redirect;
    }
}

fn releaseRedirect(
    redirect: *const Redirect,
    args: *const std.meta.ArgsTuple(@TypeOf(acceptRedirect)),
) void {
    redirect.deinit(args[0]);
}

pub fn redirectOf(
    gpa: std.mem.Allocator,
    options: *const struct { request_line: []const u8, expected: *const Expected },
) error{ OutOfMemory, AuthorizationFailed }!?Redirect {
    const line = options.request_line;
    if (options.expected.registration) |pending| {
        if (!std.mem.startsWith(u8, line, "GET ")) return null;
        const rest = line[4..];
        var buffer: [request_bytes_max]u8 = undefined;
        const fields = registrationFields(&buffer, &.{
            .target = rest[0 .. std.mem.findScalar(u8, rest, ' ') orelse return null],
            .state = options.expected.state,
            .uri = pending.uri,
        }) orelse return null;
        if (fields.invalid) return error.AuthorizationFailed;
        const grant = fields.code orelse return error.AuthorizationFailed;
        const issued = fields.client_id orelse pending.client_id orelse
            return error.AuthorizationFailed;
        if (pending.client_id) |expected| {
            if (!std.mem.eql(u8, issued, expected)) return error.AuthorizationFailed;
        }
        if (grant.len == 0 or issued.len == 0) return error.AuthorizationFailed;
        return try Redirect.dupe(&.{
            .code = grant,
            .state = options.expected.state,
            .client_id = issued,
        }, gpa);
    }
    const state = queryValue(&.{ .request_line = line, .needle = "state=" });
    const code = queryValue(&.{ .request_line = line, .needle = "code=" }) orelse {
        if (std.mem.find(u8, line, "error=") == null) return null;
        if (!std.mem.eql(u8, state orelse return null, options.expected.state)) return null;
        return error.AuthorizationFailed;
    };
    return try Redirect.dupe(&.{ .code = code, .state = state }, gpa);
}

fn registrationFields(
    buffer: *[request_bytes_max]u8,
    request: *const RegistrationRequest,
) ?RegistrationFields {
    const target = request.target;
    const at = std.mem.findScalar(u8, target, '?') orelse return null;
    const path = (std.Uri.parse(request.uri) catch unreachable).path.percent_encoded;
    if (!std.mem.eql(u8, target[0..at], path) and !std.mem.eql(u8, target[0..at], request.uri))
        return null;
    const end_query = std.mem.findScalar(u8, target, '#') orelse target.len;
    if (target.len > buffer.len) return null;
    @memcpy(buffer[0..end_query], target[0..end_query]);
    var state: ?[]const u8 = null;
    var fields: RegistrationFields = .{ .invalid = end_query != target.len };
    var matches = false;
    var start = at + 1;
    while (start < end_query) {
        const end = std.mem.findScalarPos(u8, target[0..end_query], start, '&') orelse end_query;
        const field = buffer[start..end];
        start = end + 1;
        const equals = std.mem.findScalar(u8, field, '=') orelse field.len;
        const key = formValue(field[0..equals]) catch {
            fields.invalid = true;
            continue;
        };
        const denial = std.mem.eql(u8, key, "error");
        const grant = std.mem.eql(u8, key, "code");
        if ((denial or grant) and equals < field.len) fields.has_outcome = true;
        if (denial) fields.invalid = true;
        const value = formValue(field[@min(equals + 1, field.len)..]) catch {
            fields.invalid = true;
            continue;
        };
        const slot = if (std.mem.eql(u8, key, "state"))
            &state
        else if (grant)
            &fields.code
        else if (std.mem.eql(u8, key, "client_id"))
            &fields.client_id
        else
            continue;
        if (slot.* != null) fields.invalid = true;
        if (slot == &state and std.mem.eql(u8, value, request.state)) matches = true;
        slot.* = value;
    }
    return if (matches) fields else null;
}

fn formValue(bytes: []u8) error{AuthorizationFailed}![]const u8 {
    for (bytes, 0..) |*byte, index| {
        if (byte.* == '+') byte.* = ' ';
        if (byte.* != '%') continue;
        if (index + 2 >= bytes.len or !std.ascii.isHex(bytes[index + 1]) or
            !std.ascii.isHex(bytes[index + 2])) return error.AuthorizationFailed;
    }
    return std.Uri.percentDecodeInPlace(bytes);
}

fn takeRequestLine(reader: *std.Io.Reader) Connections.ReadError![]const u8 {
    if (!std.ascii.isUpper(try reader.peekByte())) return error.StrayProtocol;
    const request_line = try reader.takeDelimiterInclusive('\n');
    return request_line[0 .. request_line.len - 1];
}

fn queryValue(query: *const Query) ?[]const u8 {
    const at = std.mem.find(u8, query.request_line, query.needle) orelse return null;
    const rest = query.request_line[at + query.needle.len ..];
    const end = std.mem.findAny(u8, rest, "& \r") orelse rest.len;
    return rest[0..end];
}

test "callback classifies a TLS handshake from its first byte" {
    var buffer: [request_bytes_max]u8 = undefined;
    var reader = std.testing.Reader.init(&buffer, &.{
        .{ .buffer = "\x16\x03\x01\x02\x00\x01\x00\x01\xfc\x03\x03" },
    });
    try std.testing.expectError(error.StrayProtocol, takeRequestLine(&reader.interface));
}

const Fake = struct {
    io: std.Io = std.testing.io,
    requests: []const []const u8 = &.{},
    read_stalls: bool = false,
    respond_fails: bool = false,
    request: []const u8 = "",
    accept_count: usize = 0,
    close_count: usize = 0,
    response_count: usize = 0,
    request_byte_count: usize = 0,
    accept_canceled: bool = false,
    read_canceled: bool = false,

    const vtable: Connections.VTable = .{
        .accept = accept,
        .readRequestLine = readRequestLine,
        .respondAuthorized = respondAuthorized,
        .hangUp = hangUp,
    };

    fn connections(self: *Fake) Connections {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn of(ptr: *anyopaque) *Fake {
        return @ptrCast(@alignCast(ptr));
    }

    fn accept(ptr: *anyopaque) std.Io.net.Server.AcceptError!void {
        const self = of(ptr);
        if (self.requests.len == 0) return waitForCancel(self.io, &self.accept_canceled);
        self.request = self.requests[0];
        self.requests = self.requests[1..];
        self.accept_count += 1;
    }

    fn readRequestLine(
        ptr: *anyopaque,
        buffer: *[request_bytes_max]u8,
    ) Connections.ReadError![]const u8 {
        const self = of(ptr);
        if (self.read_stalls) return waitForCancel(self.io, &self.read_canceled);
        var reader = std.testing.Reader.init(buffer, &.{.{ .buffer = self.request }});
        const request_line = try takeRequestLine(&reader.interface);
        self.request_byte_count = request_line.len + 1;
        return request_line;
    }

    fn respondAuthorized(ptr: *anyopaque) std.Io.Writer.Error!void {
        const self = of(ptr);
        self.response_count += 1;
        if (self.respond_fails) return error.WriteFailed;
    }

    fn hangUp(ptr: *anyopaque) void {
        of(ptr).close_count += 1;
    }
};

const FiringIo = struct {
    threaded: std.Io.Threaded,
    vtable: std.Io.VTable,
    window_ms: i64,
    spent: std.atomic.Value(bool),
    fired: std.Io.Event,

    fn init(self: *FiringIo, window_ms: i64) void {
        self.threaded = .init(std.testing.allocator, .{});
        self.vtable = self.threaded.io().vtable.*;
        self.vtable.sleep = sleep;
        self.window_ms = window_ms;
        self.spent = .init(false);
        self.fired = .unset;
    }

    fn deinit(self: *FiringIo) void {
        self.threaded.deinit();
    }

    fn io(self: *FiringIo) std.Io {
        return .{ .userdata = &self.threaded, .vtable = &self.vtable };
    }

    fn sleep(userdata: ?*anyopaque, timeout: std.Io.Timeout) std.Io.Cancelable!void {
        const threaded: *std.Io.Threaded = @ptrCast(@alignCast(userdata));
        const self: *FiringIo = @fieldParentPtr("threaded", threaded);
        const backend = threaded.io();
        const fires = switch (timeout) {
            .duration => |duration| duration.raw.toMilliseconds() == self.window_ms,
            .none, .deadline => false,
        };
        if (fires and !self.spent.swap(true, .acq_rel)) {
            self.fired.set(backend);
            return backend.checkCancel();
        }
        var never: std.Io.Event = .unset;
        try never.wait(backend);
        unreachable;
    }
};

fn waitForCancel(io: std.Io, canceled: *bool) error{Canceled} {
    var never: std.Io.Event = .unset;
    never.wait(io) catch |err| {
        canceled.* = true;
        return err;
    };
    unreachable;
}

fn receiveFake(fake: *Fake) !Redirect {
    const expected: Expected = .{ .state = "state" };
    return awaitRedirect(std.testing.allocator, fake.io, fake.connections(), &expected);
}

test "callback refuses to run without deadline concurrency" {
    var threaded: std.Io.Threaded = .init_single_threaded;
    var fake: Fake = .{
        .io = threaded.io(),
        .requests = &.{"GET /callback?code=code&state=state HTTP/1.1\r\n"},
    };
    try std.testing.expectError(error.CallbackTimeoutUnavailable, receiveFake(&fake));
    try std.testing.expectEqual(@as(usize, 0), fake.accept_count);
}

test "callback work does not start unless its deadline timer is reserved" {
    var threaded: std.Io.Threaded = .init(
        std.testing.allocator,
        .{ .concurrent_limit = .limited(1) },
    );
    defer threaded.deinit();
    var fake: Fake = .{
        .io = threaded.io(),
        .requests = &.{"GET /callback?code=code&state=state HTTP/1.1\r\n"},
    };
    try std.testing.expectError(error.CallbackTimeoutUnavailable, receiveFake(&fake));
    try std.testing.expectEqual(@as(usize, 0), fake.accept_count);
}

test "callback accept has an aggregate deadline" {
    var clock: FiringIo = undefined;
    clock.init(callback_timeout_ms);
    defer clock.deinit();
    var fake: Fake = .{ .io = clock.io() };
    try std.testing.expectError(error.CallbackTimeout, receiveFake(&fake));
    try std.testing.expect(fake.accept_canceled);
    try std.testing.expectEqual(@as(usize, 0), fake.accept_count);
    try std.testing.expectEqual(@as(usize, 0), fake.close_count);
}

test "a stalled request line cannot extend the aggregate deadline" {
    var clock: FiringIo = undefined;
    clock.init(callback_timeout_ms);
    defer clock.deinit();
    var fake: Fake = .{
        .io = clock.io(),
        .requests = &.{"GET /callback?code=code&state=state HTTP/1.1\r\n"},
        .read_stalls = true,
    };
    try std.testing.expectError(error.CallbackTimeout, receiveFake(&fake));
    try std.testing.expect(fake.read_canceled);
    try std.testing.expectEqual(@as(usize, 1), fake.accept_count);
    try std.testing.expectEqual(@as(usize, 1), fake.close_count);
    try std.testing.expectEqual(@as(usize, 0), fake.response_count);
}

test "callback request has an explicit wire byte limit" {
    var request: [request_bytes_max + 1]u8 = @splat('x');
    const prefix = "GET /callback?padding=";
    @memcpy(request[0..prefix.len], prefix);
    request[request.len - 1] = '\n';
    var fake: Fake = .{ .requests = &.{&request} };
    try std.testing.expectError(error.CallbackRequestTooLarge, receiveFake(&fake));
    try std.testing.expectEqual(@as(usize, 1), fake.close_count);
    try std.testing.expectEqual(@as(usize, 0), fake.response_count);
}

test "callback accepts a request at the wire byte limit" {
    var request: [request_bytes_max]u8 = @splat('x');
    const prefix = "GET /callback?code=code&state=state&padding=";
    @memcpy(request[0..prefix.len], prefix);
    request[request.len - 1] = '\n';

    var fake: Fake = .{ .requests = &.{&request} };
    const callback = try receiveFake(&fake);
    defer callback.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("code", callback.code);
    try std.testing.expectEqualStrings("state", callback.state.?);
    try std.testing.expectEqual(request.len, fake.request_byte_count);
}

test "callback accepts normal requests for both provider paths" {
    for ([_][]const u8{
        "GET /callback?code=anthropic-code&state=anthropic-state HTTP/1.1\r\n",
        "GET /auth/callback?code=openai-code&state=openai-state HTTP/1.1\r\n",
    }) |request| {
        var fake: Fake = .{ .requests = &.{request} };
        const callback = try receiveFake(&fake);
        defer callback.deinit(std.testing.allocator);
        try std.testing.expect(std.mem.endsWith(u8, callback.code, "code"));
        try std.testing.expect(std.mem.endsWith(u8, callback.state.?, "state"));
        try std.testing.expectEqual(@as(usize, 1), fake.close_count);
        try std.testing.expectEqual(@as(usize, 1), fake.response_count);
    }
}

test "callback ignores stray connections until the real redirect arrives" {
    try expectRedirectOnLastRequest(&.{
        "GET /callback?code=code&state=state HTTP/1.1\r",
        "GET /favicon.ico HTTP/1.1\r\n",
        "GET /callback?code=code&state=state HTTP/1.1\r\n",
    });
}

test "callback ignores a TLS handshake until the real redirect arrives" {
    try expectRedirectOnLastRequest(&.{
        "\x16\x03\x01\x02\x00\x01\x00\x01\xfc\x03\x03",
        "GET /auth/callback?code=code&state=state HTTP/1.1\r\n",
    });
}

fn expectRedirectOnLastRequest(requests: []const []const u8) !void {
    var fake: Fake = .{ .requests = requests };
    const callback = try receiveFake(&fake);
    defer callback.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("code", callback.code);
    try std.testing.expectEqualStrings("state", callback.state orelse return error.MissingState);
    try std.testing.expectEqual(requests.len, fake.accept_count);
    try std.testing.expectEqual(requests.len, fake.close_count);
    try std.testing.expectEqual(1, fake.response_count);
}

test "a torn success response does not fail an authorized login" {
    var fake: Fake = .{
        .requests = &.{"GET /auth/callback?code=code&state=state HTTP/1.1\r\n"},
        .respond_fails = true,
    };
    const callback = try receiveFake(&fake);
    defer callback.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("code", callback.code);
    try std.testing.expectEqualStrings("state", callback.state.?);
    try std.testing.expectEqual(@as(usize, 1), fake.response_count);
    try std.testing.expectEqual(@as(usize, 1), fake.close_count);
}

test "callback provider error redirects close without success response" {
    for ([_][]const u8{
        "GET /callback?error=access_denied&state=state HTTP/1.1\r\n",
        "GET /auth/callback?state=state&error=access_denied HTTP/1.1\r\n",
        "GET /callback?error=a_code_no_one_registered&state=state HTTP/1.1\r\n",
    }) |request| {
        var fake: Fake = .{ .requests = &.{request} };
        try std.testing.expectError(error.AuthorizationFailed, receiveFake(&fake));
        try std.testing.expectEqual(@as(usize, 1), fake.close_count);
        try std.testing.expectEqual(@as(usize, 0), fake.response_count);
    }
}

test "an error redirect of another sign-in cannot end the wait" {
    try expectRedirectOnLastRequest(&.{
        "GET /callback?error=access_denied&state=another HTTP/1.1\r\n",
        "GET /callback?error=server_error HTTP/1.1\r\n",
        "GET /callback?code=code&state=state HTTP/1.1\r\n",
    });
}

test "a grant without state still completes the redirect" {
    var fake: Fake = .{ .requests = &.{"GET /callback?code=code HTTP/1.1\r\n"} };
    const callback = try receiveFake(&fake);
    defer callback.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("code", callback.code);
    try std.testing.expect(callback.state == null);
    try std.testing.expectEqual(@as(usize, 1), fake.close_count);
    try std.testing.expectEqual(@as(usize, 1), fake.response_count);
}

test "callback cancellation closes acquired connections" {
    var accepting: Fake = .{};
    var accept_future = try accepting.io.concurrent(receiveFake, .{&accepting});
    try std.testing.expectError(error.Canceled, accept_future.cancel(accepting.io));
    try std.testing.expect(accepting.accept_canceled);
    try std.testing.expectEqual(@as(usize, 0), accepting.close_count);

    var reading: Fake = .{
        .requests = &.{"GET /callback?code=code&state=state HTTP/1.1\r\n"},
        .read_stalls = true,
    };
    var read_future = try reading.io.concurrent(receiveFake, .{&reading});
    try std.testing.expectError(error.Canceled, read_future.cancel(reading.io));
    try std.testing.expect(reading.read_canceled);
    try std.testing.expectEqual(@as(usize, 1), reading.close_count);
}

test "a pasted state line must hold a callback outcome and fit the request line" {
    try std.testing.expect(holdsStateRedirect(
        "https://localhost:1455/auth/callback?code=paste-code&state=paste-state",
    ));
    try std.testing.expect(holdsStateRedirect("code=paste-code&state=paste-state"));
    try std.testing.expect(holdsStateRedirect(
        "https://localhost:1455/auth/callback?error=access_denied&state=paste-state",
    ));
    try std.testing.expect(holdsStateRedirect(
        "https://localhost:1455/auth/callback?error=server_error",
    ));
    try std.testing.expect(!holdsStateRedirect(""));
    try std.testing.expect(!holdsStateRedirect("https://localhost:1455/auth/callback"));
    try std.testing.expect(!holdsStateRedirect("code=a&state=b with a space"));
    try std.testing.expect(!holdsStateRedirect("code=a&state=b\x1b"));
    try std.testing.expect(!holdsStateRedirect(
        "https://localhost:1455/auth/callback?code=only",
    ));
    try std.testing.expect(!holdsStateRedirect(
        "https://localhost:1455/auth/callback?state=only",
    ));
    var oversized: [paste_bytes_max + 1]u8 = @splat('x');
    @memcpy(oversized[0.."code=x&state=".len], "code=x&state=");
    try std.testing.expect(!holdsStateRedirect(&oversized));
}

test "a maximal paste frames a request line at the wire byte limit" {
    var line: [paste_bytes_max]u8 = @splat('x');
    const prefix = "/callback?code=code&state=state&padding=";
    @memcpy(line[0..prefix.len], prefix);
    try std.testing.expect(holdsStateRedirect(&line));

    var request: [request_bytes_max]u8 = undefined;
    const framed = try std.mem.print(&request, "GET {s} HTTP/1.1\r\n", .{&line});
    try std.testing.expectEqual(request.len, framed.len);

    var fake: Fake = .{ .requests = &.{framed} };
    const callback = try receiveFake(&fake);
    defer callback.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("code", callback.code);
    try std.testing.expectEqualStrings("state", callback.state.?);
    try std.testing.expectEqual(request.len, fake.request_byte_count);
}

test "callback replay distinguishes a canceled socket write from a failed write" {
    const FakeSocket = struct {
        fn connect(
            _: ?*anyopaque,
            address: *const std.Io.net.IpAddress,
            _: std.Io.net.IpAddress.ConnectOptions,
        ) std.Io.net.IpAddress.ConnectError!std.Io.net.Socket {
            return .{ .handle = 0, .address = address.* };
        }

        fn close(_: ?*anyopaque, _: []const std.Io.net.Socket) void {}

        fn write(
            ptr: ?*anyopaque,
            operation: std.Io.Operation,
        ) std.Io.Cancelable!std.Io.Operation.Result {
            std.debug.assert(operation == .net_write);
            const canceled: *const bool = @ptrCast(ptr.?);
            if (canceled.*) return error.Canceled;
            return .{ .net_write = error.ConnectionRefused };
        }
    };
    var vtable = std.testing.io.vtable.*;
    vtable.netConnectIp = FakeSocket.connect;
    vtable.netClose = FakeSocket.close;
    vtable.operate = FakeSocket.write;
    var canceled = false;
    var socket: Socket = .{ .io = .{ .vtable = &vtable, .userdata = &canceled } };
    const loopback = socket.loopback();
    const line = "http://localhost:53692/callback?code=abc&state=state";
    try std.testing.expectError(error.WriteFailed, loopback.replay(53692, line));
    canceled = true;
    try std.testing.expectError(error.Canceled, loopback.replay(53692, line));
}

test "a replayed paste line completes the redirect wait" {
    const replay = try replayLine(
        "https://localhost:1455/auth/callback?code=paste-code&state=paste-state",
    );
    const redirect = try replay.verdict;
    defer redirect.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("paste-code", redirect.code);
    try std.testing.expectEqualStrings("paste-state", redirect.state.?);
}

test "a replayed denial line ends the redirect wait with the listener's verdict" {
    const replay = try replayLine(
        "https://localhost:1455/auth/callback?error=access_denied&state=paste-state",
    );
    defer if (replay.verdict) |redirect| redirect.deinit(std.testing.allocator) else |_| {};
    try std.testing.expectError(error.AuthorizationFailed, replay.verdict);
}

fn replayLine(line: []const u8) !struct { verdict: Loopback.ReceiveError!Redirect } {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var socket: Socket = .{ .io = io };
    const loopback = socket.loopback();
    try loopback.listen(0);
    defer loopback.close();
    const port = socket.server.?.socket.address.getPort();
    const expected: Expected = .{ .state = "paste-state" };
    var future = try io.concurrent(Loopback.receive, .{ loopback, gpa, &expected });
    errdefer if (future.cancel(io)) |redirect| redirect.deinit(gpa) else |_| {};

    try loopback.replay(port, line);
    return .{ .verdict = future.await(io) };
}

test "a silent connection cannot blind the listener to a replayed paste" {
    const gpa = std.testing.allocator;
    var clock: FiringIo = undefined;
    clock.init(request_line_timeout_ms);
    defer clock.deinit();
    const io = clock.io();
    var socket: Socket = .{ .io = io };
    const loopback = socket.loopback();
    try loopback.listen(0);
    defer loopback.close();
    const port = socket.server.?.socket.address.getPort();
    const expected: Expected = .{ .state = "paste-state" };
    var future = try io.concurrent(Loopback.receive, .{ loopback, gpa, &expected });
    errdefer if (future.cancel(io)) |redirect| redirect.deinit(gpa) else |_| {};

    var silent_address: std.Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    const silent = try silent_address.connect(io, .{ .mode = .stream, .protocol = .tcp });
    defer silent.close(io);
    try clock.fired.wait(io);

    try loopback.replay(port, "http://localhost:53692/callback?code=paste-code&state=paste-state");
    const redirect = try future.await(io);
    defer redirect.deinit(gpa);
    try std.testing.expectEqualStrings("paste-code", redirect.code);
}

const registration: Expected = .{
    .state = "match",
    .registration = .{ .uri = "http://127.0.0.1:1455/auth/callback" },
};

test "an oversized stray request does not end a registration" {
    var fake: Fake = .{ .requests = &.{
        "GET /auth/callback?state=other&code=" ++ core.text.repeat("x", request_bytes_max) ++
            " HTTP/1.1\r\n",
        "GET /auth/callback?code=real&state=match&client_id=a HTTP/1.1\r\n",
    } };
    const gpa = std.testing.allocator;
    const redirect = try awaitRedirect(gpa, fake.io, fake.connections(), &registration);
    defer redirect.deinit(gpa);
    try std.testing.expectEqualStrings("real", redirect.code);
    try std.testing.expectEqual(1, fake.response_count);
}

test "a registration accepts only the expected loopback path and state and unambiguous fields" {
    const gpa = std.testing.allocator;
    for ([_][]const u8{
        "GET /callback?code=x&state=match&client_id=a HTTP/1.1",
        "GET http://localhost:1455/auth/callback?code=x&state=match&client_id=a HTTP/1.1",
        "GET /auth/callback?code=x&state=other&client_id=a HTTP/1.1",
        "GET /auth/callback?error=access_denied&state=other HTTP/1.1",
        "GET /auth/callback?code=x&notstate=match&client_id=a HTTP/1.1",
        "GET /auth/callback?code=x&code=y HTTP/1.1",
        "GET /auth/callback?code=%xz&state=other HTTP/1.1",
        "GET /auth/callback?state=%&error=access_denied HTTP/1.1",
        "GET /auth/callback?client_id=a&client_id=b&state=other HTTP/1.1",
        "GET /auth/callback?state=other&state=wrong HTTP/1.1",
        "GET /auth/callback?state=other#fragment HTTP/1.1",
    }) |line| {
        try std.testing.expect(try redirectOf(gpa, &.{
            .request_line = line,
            .expected = &registration,
        }) == null);
        try std.testing.expect(!holdsRegistrationRedirect(&.{
            .target = line["GET ".len .. line.len - " HTTP/1.1".len],
            .uri = registration.registration.?.uri,
            .state = registration.state,
        }));
    }
    for ([_][]const u8{
        "GET /auth/callback?code=x&state=match&state=other&client_id=a HTTP/1.1",
        "GET /auth/callback?state=other&st%61te=m%61tch&code=x&client_id=a HTTP/1.1",
        "GET /auth/callback?state=match&state=match&code=x&client_id=a HTTP/1.1",
        "GET /auth/callback?code=x&code=y&state=match&client_id=a HTTP/1.1",
        "GET /auth/callback?%x=x&code=x&state=match&client_id=a HTTP/1.1",
        "GET /auth/callback?code=x&client_id=a&state=match#fragment HTTP/1.1",
        "GET /auth/callback?code=x&state=match&client_id=a&client%5Fid=b HTTP/1.1",
        "GET /auth/callback?code=%xz&state=match&client_id=a HTTP/1.1",
        "GET /auth/callback?code=x&state=match&client_id=a&error=access_denied HTTP/1.1",
    }) |line| {
        try std.testing.expectError(error.AuthorizationFailed, redirectOf(gpa, &.{
            .request_line = line,
            .expected = &registration,
        }));
        try std.testing.expect(holdsRegistrationRedirect(&.{
            .target = line["GET ".len .. line.len - " HTTP/1.1".len],
            .uri = registration.registration.?.uri,
            .state = registration.state,
        }));
    }
    try std.testing.checkAllAllocationFailures(
        core.testing.no_resize_allocator,
        expectRegistration,
        .{},
    );
}

fn expectRegistration(gpa: std.mem.Allocator) !void {
    const redirect = (try redirectOf(gpa, &.{
        .request_line = "GET /auth/callback?state=match&code=a%26b+c&client_id=d%2Be HTTP/1.1",
        .expected = &registration,
    })).?;
    defer redirect.deinit(gpa);
    try std.testing.expectEqualStrings("a&b c", redirect.code);
    try std.testing.expectEqualStrings("d+e", redirect.client_id.?);
}
