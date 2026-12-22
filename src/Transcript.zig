const std = @import("std");
const application = @import("application");

const ui = @import("ui/root.zig");

const Transcript = @This();

gpa: std.mem.Allocator,
block_list: std.ArrayList(ui.Block) = .empty,
projection: ?Projection = null,

const Projection = struct {
    count: usize,
    stable: usize,
};

const Change = struct { index: usize, same_block: bool };

pub const Run = struct {
    previous_end_ms: ?i64 = null,
    started_ms: ?i64 = null,
    counts: ui.Block.Work.Counts = .{},

    pub fn include(self: *Run, opened_ms: i64) void {
        const start = @max(opened_ms, self.previous_end_ms orelse opened_ms);
        self.started_ms = @min(start, self.started_ms orelse start);
    }
};

pub fn init(gpa: std.mem.Allocator) Transcript {
    return .{ .gpa = gpa };
}

pub fn deinit(self: *Transcript) void {
    for (self.block_list.items) |*block| block.deinit(self.gpa);
    self.block_list.deinit(self.gpa);
}

pub fn append(self: *Transcript, source: *const ui.Block.Source) !void {
    try self.block_list.ensureUnusedCapacity(self.gpa, 1);
    self.block_list.appendAssumeCapacity(try .init(self.gpa, source));
}

pub fn find(self: *const Transcript, id: u64) ?usize {
    var index = self.block_list.items.len;
    while (index > 0) {
        index -= 1;
        if (self.block_list.items[index].record_id == id) return index;
    }
    return null;
}

pub fn replace(self: *Transcript, index: usize, block: ui.Block) void {
    const previous = &self.block_list.items[index];
    var replacement = block;
    if (previous.sameContent(&replacement)) {
        defer replacement.deinit(self.gpa);
        previous.resets_work_clock = replacement.resets_work_clock;
        const work = replacement.work orelse {
            previous.work = null;
            return;
        };
        if (previous.work) |*kept| {
            kept.started_ms = work.started_ms;
            kept.end = work.end;
        } else previous.work = work;
        return;
    }
    replacement.adoptCache(previous);
    previous.deinit(self.gpa);
    previous.* = replacement;
}

pub fn remove(self: *Transcript, ids: []const u64) void {
    var kept: usize = 0;
    for (self.block_list.items) |*block| {
        if (listed(block, ids)) {
            self.invalidateFrom(kept);
            block.deinit(self.gpa);
        } else {
            self.block_list.items[kept] = block.*;
            kept += 1;
        }
    }
    self.block_list.shrinkRetainingCapacity(kept);
}

fn listed(block: *const ui.Block, ids: []const u64) bool {
    const id = block.record_id orelse return false;
    return std.mem.findScalar(u64, ids, id) != null;
}

pub fn truncate(self: *Transcript, count: usize) void {
    self.invalidateFrom(count);
    for (self.block_list.items[count..]) |*block| block.deinit(self.gpa);
    self.block_list.shrinkRetainingCapacity(count);
}

fn invalidateFrom(self: *Transcript, index: usize) void {
    const projection = if (self.projection) |*value| value else return;
    projection.stable = @min(projection.stable, index);
}

pub fn firstChange(self: *const Transcript, epoch: u64) ?Change {
    const projection = self.projection orelse return null;
    const blocks = self.block_list.items;
    for (blocks[0..projection.stable], 0..) |*block, index| {
        if (block.rewritten(epoch)) return .{ .index = index, .same_block = true };
    }
    if (projection.stable == projection.count and projection.stable == blocks.len) return null;
    return .{ .index = projection.stable, .same_block = false };
}

pub fn markProjected(self: *Transcript) void {
    const count = self.block_list.items.len;
    self.projection = .{ .count = count, .stable = count };
}

pub fn present(self: *Transcript, mode: ui.Block.Mode) Run {
    const items = self.block_list.items;
    for (items) |*block| block.present(mode);
    if (mode.verbose) return .{};
    var run: Run = .{};
    var index: usize = 0;
    while (index < items.len) {
        if (items[index].work == null) {
            if (items[index].resets_work_clock) run = .{};
            index += 1;
            continue;
        }
        const first = index;
        while (index < items.len and items[index].work != null) : (index += 1) {
            const block = &items[index];
            run.include(block.work.?.started_ms);
            if (block.content == .tool_result) run.counts.add(block.content.tool_result.subagent);
            if (index != first) block.presentWork(null);
        }
        if (items[index - 1].work.?.end) |closed| {
            items[first].presentWork(&.{
                .elapsed_ms = closed.time_ms - run.started_ms.?,
                .counts = run.counts,
                .state = .{ .closed = closed.status },
            });
            run = .{ .previous_end_ms = closed.time_ms };
        } else {
            items[first].presentWork(null);
            if (index < items.len) run = .{};
        }
    }
    return run;
}
