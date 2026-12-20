const std = @import("std");

pub const Group = extern struct {
    mask: u64,
    number: u16,
    reserved: [3]u16,
};

const Core = struct {
    id: u32,
    index: u8,
    cache: u8,
    performance: u8,
    parked: bool,
};

pub const Layout = struct {
    cores: [64]?Core = @splat(null),
    logical: usize = 0,

    pub fn read(bytes: []const u8, group: Group) error{InvalidLayout}!Layout {
        var result: Layout = .{};
        var data = bytes;
        while (data.len != 0) {
            if (data.len < 8) return error.InvalidLayout;
            const size = std.mem.readInt(u32, data[0..4], .little);
            if (size < 8 or size > data.len) return error.InvalidLayout;
            defer data = data[size..];
            if (std.mem.readInt(u32, data[4..8], .little) != 0) continue;
            if (size < 20) return error.InvalidLayout;
            if (std.mem.readInt(u16, data[12..14], .little) != group.number) continue;
            const index = data[14];
            const core = data[15];
            if (index >= 64 or core >= 64) return error.InvalidLayout;
            if (group.mask & (@as(u64, 1) << @intCast(index)) == 0) continue;
            const flags = data[19];
            if (flags & 6 == 2 or flags & 8 != 0) continue;
            result.logical += 1;
            const parked = flags & 1 != 0;
            if (result.cores[core]) |prev| {
                if (prev.parked == parked and prev.index < index) continue;
                if (!prev.parked and parked) continue;
            }
            result.cores[core] = .{
                .id = std.mem.readInt(u32, data[8..12], .little),
                .index = index,
                .cache = data[16],
                .performance = data[18],
                .parked = parked,
            };
        }
        return result;
    }

    pub fn select(self: *const Layout, ids: *[64]u32, minimum: usize) usize {
        var threshold: u8 = 255;
        while (true) {
            var next: u8 = 0;
            var eligible: usize = 0;
            var fastest = threshold;
            var sizes: [256]u8 = @splat(0);
            var largest: u8 = 0;
            for (&self.cores) |entry| {
                const core = entry orelse continue;
                if (core.parked) continue;
                if (core.performance < threshold) {
                    next = @max(next, core.performance);
                    continue;
                }
                eligible += 1;
                fastest = @max(fastest, core.performance);
                sizes[core.cache] += 1;
                if (sizes[core.cache] > sizes[largest]) largest = core.cache;
            }
            if (eligible >= minimum) {
                var count: usize = 0;
                for (&self.cores) |entry| {
                    const core = entry orelse continue;
                    if (core.parked or core.performance < threshold) continue;
                    if (fastest == threshold and sizes[largest] >= minimum and core.cache != largest) continue;
                    ids[count] = core.id;
                    count += 1;
                }
                return if (count == self.logical) 0 else count;
            }
            if (threshold == 0) return 0;
            threshold = next;
        }
    }
};

fn record(id: u32, group: u16, index: u8, core: u8, cache: u8, performance: u8, flags: u8) [32]u8 {
    var data: [32]u8 = @splat(0);
    data[0] = data.len;
    std.mem.writeInt(u32, data[8..12], id, .little);
    std.mem.writeInt(u16, data[12..14], group, .little);
    data[14..20].* = .{ index, core, cache, 0, performance, flags };
    return data;
}

const all: Group = .{ .mask = ~@as(u64, 0), .number = 0, .reserved = @splat(0) };

test "workers use fast physical cores rather than their siblings or efficiency cores" {
    const data = record(1000, 0, 6, 0, 0, 2, 0) ++ record(93, 0, 1, 0, 0, 2, 0) ++
        record(500, 0, 2, 1, 0, 2, 0) ++ record(61, 0, 3, 2, 0, 2, 0) ++
        record(75, 0, 4, 3, 0, 2, 0) ++ record(10, 0, 5, 4, 0, 0, 0);
    const layout = try Layout.read(&data, all);
    var ids: [64]u32 = undefined;
    try std.testing.expectEqualSlices(u32, &.{ 93, 500, 61, 75 }, ids[0..layout.select(&ids, 4)]);
}

test "a split cache with more than eight cores keeps one large pool in the worker group" {
    var data: [12][32]u8 = undefined;
    for (&data, 0..) |*r, i| {
        const n: u8 = @intCast(i);
        r.* = record(200 + n, 1, n, n, if (i < 5) 1 else 2, 0, 0);
    }
    var group = all;
    group.number = 1;
    const layout = try Layout.read(std.mem.asBytes(&data), group);
    var ids: [64]u32 = undefined;
    try std.testing.expectEqualSlices(u32, &.{ 205, 206, 207, 208, 209, 210, 211 }, ids[0..layout.select(&ids, 4)]);
}

test "affinity masks, parking and reservations never force workers onto unavailable cores" {
    const data = record(1, 0, 0, 0, 0, 1, 0) ++ record(2, 0, 1, 0, 0, 1, 1) ++
        record(3, 0, 2, 0, 0, 1, 0) ++ record(4, 0, 3, 3, 0, 1, 6) ++
        record(5, 0, 4, 4, 0, 0, 2) ++ record(6, 0, 5, 5, 0, 0, 8) ++
        record(7, 0, 6, 6, 1, 0, 0) ++ record(8, 0, 63, 63, 1, 0, 0) ++
        record(9, 1, 6, 6, 1, 2, 0);
    var group = all;
    group.mask &= ~@as(u64, 1);
    const layout = try Layout.read(&data, group);
    var ids: [64]u32 = undefined;
    try std.testing.expectEqual(5, layout.logical);
    try std.testing.expectEqualSlices(u32, &.{ 3, 4, 7, 8 }, ids[0..layout.select(&ids, 4)]);
    group.mask >>= 1;
    const small = try Layout.read(&data, group);
    try std.testing.expectEqual(0, small.select(&ids, 4));
}

test "unknown records are skipped and truncated CPU records are rejected" {
    const data = [_]u8{ 8, 0, 0, 0, 2, 0, 0, 0 } ++ record(7, 0, 1, 1, 0, 0, 0);
    try std.testing.expectEqual(1, (try Layout.read(&data, all)).logical);
    try std.testing.expectError(error.InvalidLayout, Layout.read(data[0 .. data.len - 1], all));
    try std.testing.expectError(error.InvalidLayout, Layout.read(&@as([8]u8, @splat(0)), all));
}
