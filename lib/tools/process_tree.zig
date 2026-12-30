const builtin = @import("builtin");
const std = @import("std");

const entries_max = 8192;
const groups_max = 256;
const rounds_max = 64;
const directory_reads_max = 1024;
const directory_bytes_max = 8192;
const stat_bytes_max = 512;

const Entry = struct {
    process: std.posix.pid_t,
    parent: std.posix.pid_t,
    group: std.posix.pid_t,
    stopped: bool,
};

const Groups = struct {
    ids: [groups_max]std.posix.pid_t = undefined,
    count: usize = 0,

    fn found(self: *const Groups) []const std.posix.pid_t {
        return self.ids[0..self.count];
    }

    fn contains(self: *const Groups, group: std.posix.pid_t) bool {
        return std.mem.findScalar(std.posix.pid_t, self.found(), group) != null;
    }

    fn add(self: *Groups, group: std.posix.pid_t) void {
        if (self.count == groups_max) return;
        self.ids[self.count] = group;
        self.count += 1;
    }
};

pub fn kill(group: std.posix.pid_t) void {
    var groups: Groups = .{};
    groups.add(group);
    signal(group, .STOP);
    var buffer: [entries_max]Entry = undefined;
    for (0..rounds_max) |_| {
        const entries = snapshot(&buffer);
        const known = groups.count;
        expand(&groups, entries);
        for (groups.found()[known..]) |new_group| signal(new_group, .STOP);
        if (groups.count == known and frozen(&groups, entries)) break;
    }
    for (groups.found()) |found_group| signal(found_group, .KILL);
}

fn signal(group: std.posix.pid_t, value: std.posix.SIG) void {
    std.debug.assert(group > 1);
    _ = std.posix.system.kill(-group, value);
}

fn expand(groups: *Groups, entries: []const Entry) void {
    for (0..groups_max) |_| {
        const count = groups.count;
        for (entries) |entry| {
            if (groups.contains(entry.group)) continue;
            const parent = find(entries, entry.parent) orelse continue;
            if (groups.contains(parent.group)) groups.add(entry.group);
        }
        if (groups.count == count) return;
    }
}

fn frozen(groups: *const Groups, entries: []const Entry) bool {
    for (entries) |entry| {
        if (groups.contains(entry.group) and !entry.stopped) return false;
    }
    return true;
}

fn find(entries: []const Entry, process: std.posix.pid_t) ?Entry {
    const index = std.sort.binarySearch(Entry, entries, process, orderProcess) orelse return null;
    return entries[index];
}

fn orderProcess(process: std.posix.pid_t, entry: Entry) std.math.Order {
    return std.math.order(process, entry.process);
}

fn processBefore(_: void, left: Entry, right: Entry) bool {
    return left.process < right.process;
}

fn snapshot(buffer: *[entries_max]Entry) []Entry {
    const count = switch (builtin.os.tag) {
        .linux => linux.list(buffer),
        else => if (builtin.os.tag.isDarwin()) darwin.list(buffer) else 0,
    };
    const entries = buffer[0..count];
    std.sort.pdq(Entry, entries, {}, processBefore);
    return entries;
}

fn parseStat(text: []const u8, process: std.posix.pid_t) ?Entry {
    const name_end = std.mem.findScalarLast(u8, text, ')') orelse return null;
    var fields = std.mem.tokenizeScalar(u8, text[name_end + 1 ..], ' ');
    const state = fields.next() orelse return null;
    const parent = fields.next() orelse return null;
    const group = fields.next() orelse return null;
    return .{
        .process = process,
        .parent = std.fmt.parseInt(std.posix.pid_t, parent, 10) catch return null,
        .group = std.fmt.parseInt(std.posix.pid_t, group, 10) catch return null,
        .stopped = switch (state[0]) {
            'T', 't', 'Z', 'X' => true,
            else => false,
        },
    };
}

const linux = struct {
    fn list(buffer: *[entries_max]Entry) usize {
        const opened = std.os.linux.open("/proc", .{ .DIRECTORY = true, .CLOEXEC = true }, 0);
        if (std.os.linux.errno(opened) != .SUCCESS) return 0;
        const directory: std.os.linux.fd_t = @intCast(opened);
        defer _ = std.os.linux.close(directory);
        var records: [directory_bytes_max]u8 align(@alignOf(std.os.linux.dirent64)) = undefined;
        var count: usize = 0;
        for (0..directory_reads_max) |_| {
            const read = std.os.linux.getdents64(directory, &records, records.len);
            if (std.os.linux.errno(read) != .SUCCESS or read == 0) break;
            var offset: usize = 0;
            for (0..read) |_| {
                if (offset >= read) break;
                const record: *align(1) const std.os.linux.dirent64 = @ptrCast(&records[offset]);
                if (record.reclen == 0) break;
                const name_start = offset + @offsetOf(std.os.linux.dirent64, "name");
                offset += record.reclen;
                const name = std.mem.sliceTo(records[name_start..@min(offset, read)], 0);
                const process = std.fmt.parseInt(std.posix.pid_t, name, 10) catch continue;
                buffer[count] = readEntry(directory, name, process) orelse continue;
                count += 1;
                if (count == entries_max) return count;
            }
        }
        return count;
    }

    fn readEntry(directory: std.os.linux.fd_t, name: []const u8, process: std.posix.pid_t) ?Entry {
        var path: [32]u8 = undefined;
        const sub_path = std.fmt.bufPrintSentinel(&path, "{s}/stat", .{name}, 0) catch return null;
        const opened = std.os.linux.openat(directory, sub_path, .{ .CLOEXEC = true }, 0);
        if (std.os.linux.errno(opened) != .SUCCESS) return null;
        const file: std.os.linux.fd_t = @intCast(opened);
        defer _ = std.os.linux.close(file);
        var text: [stat_bytes_max]u8 = undefined;
        const read = std.os.linux.read(file, &text, text.len);
        if (std.os.linux.errno(read) != .SUCCESS) return null;
        return parseStat(text[0..read], process);
    }
};

const darwin = struct {
    const short_info_flavor = 13;
    const status_stopped = 4;

    const ShortInfo = extern struct {
        process: u32,
        parent: u32,
        group: u32,
        status: u32,
        command: [16]u8,
        flags: u32,
        user: u32,
        user_group: u32,
        real_user: u32,
        real_group: u32,
        saved_user: u32,
        saved_group: u32,
        reserved: u32,
    };

    extern "c" fn proc_listallpids(buffer: ?*anyopaque, size: c_int) c_int;
    extern "c" fn proc_pidinfo(
        process: c_int,
        flavor: c_int,
        argument: u64,
        buffer: ?*anyopaque,
        size: c_int,
    ) c_int;

    fn list(buffer: *[entries_max]Entry) usize {
        var processes: [entries_max]c_int = undefined;
        const listed = proc_listallpids(&processes, @sizeOf(@TypeOf(processes)));
        if (listed <= 0) return 0;
        var count: usize = 0;
        for (processes[0..@min(@as(usize, @intCast(listed)), entries_max)]) |process| {
            var info: ShortInfo = undefined;
            const size = proc_pidinfo(process, short_info_flavor, 0, &info, @sizeOf(ShortInfo));
            if (size != @sizeOf(ShortInfo)) continue;
            buffer[count] = .{
                .process = @bitCast(info.process),
                .parent = @bitCast(info.parent),
                .group = @bitCast(info.group),
                .stopped = info.status == status_stopped,
            };
            count += 1;
        }
        return count;
    }
};

test "a walk adds the group of each descendant, skips other processes, and sees a running member" {
    const entries = [_]Entry{
        .{ .process = 1, .parent = 0, .group = 1, .stopped = false },
        .{ .process = 100, .parent = 50, .group = 100, .stopped = true },
        .{ .process = 101, .parent = 100, .group = 101, .stopped = true },
        .{ .process = 102, .parent = 101, .group = 101, .stopped = true },
        .{ .process = 103, .parent = 1, .group = 100, .stopped = true },
        .{ .process = 104, .parent = 103, .group = 104, .stopped = false },
        .{ .process = 105, .parent = 104, .group = 105, .stopped = true },
        .{ .process = 200, .parent = 1, .group = 200, .stopped = false },
    };
    var groups: Groups = .{};
    groups.add(100);
    expand(&groups, &entries);
    try std.testing.expectEqualSlices(std.posix.pid_t, &.{ 100, 101, 104, 105 }, groups.found());
    try std.testing.expect(!frozen(&groups, &entries));
}

test "a stat line yields the parent, the group, and the stop, also with a parenthesis in the name" {
    const entry = parseStat("4242 (a) b) T 4200 4201 4201 0 -1 4194560", 4242).?;
    try std.testing.expectEqual(@as(std.posix.pid_t, 4200), entry.parent);
    try std.testing.expectEqual(@as(std.posix.pid_t, 4201), entry.group);
    try std.testing.expect(entry.stopped);
    try std.testing.expect(!parseStat("4242 (a) S 4200 4201", 4242).?.stopped);
    try std.testing.expect(parseStat("4242 (a", 4242) == null);
}
