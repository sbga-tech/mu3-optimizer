const std = @import("std");

const window = 64;
const majority = window / 2 + 1;
const fraction = 256;
const stall_periods = 2;

pub fn stallFrames(period: i32, cap: i32, buffer: i32) i64 {
    return @as(i64, if (cap == buffer) @max(period, buffer) else period) * stall_periods;
}

pub const Kind = enum { unknown, engine, stepped, smooth, irregular };

const Samples = struct {
    values: [window]i32 = undefined,
    count: usize = 0,

    fn push(s: *Samples, n: i32) bool {
        s.values[s.count] = n;
        s.count += 1;
        if (s.count < window) return false;
        s.count = 0;
        std.mem.sort(i32, &s.values, {}, std.sort.asc(i32));
        return true;
    }

    fn typical(s: *const Samples) ?i64 {
        const middle = s.values[window / 2];
        var sum: i64 = 0;
        var count: i64 = 0;
        for (s.values) |value| {
            if (@abs(value - middle) > 1) continue;
            sum += value;
            count += 1;
        }
        if (count < majority) return null;
        return @divTrunc(sum * fraction, count);
    }
};

pub const Observation = struct {
    kind: Kind = .unknown,
    period: i32 = 0,
    scaled_step: i64 = 0,
    drops: Samples = .{},

    pub fn engine(period: i32) Observation {
        return .{ .period = period, .kind = if (period > 0) .engine else .unknown };
    }

    pub fn observe(o: *Observation, drop: i32, server: i32, declared: i32) void {
        if (!o.drops.push(drop)) return;
        if (o.drops.values[window / 2] < server) {
            if (declared <= 0) return;
            o.kind = .smooth;
            o.period = declared;
        } else if (o.drops.typical()) |step| {
            o.kind = .stepped;
            o.scaled_step = step;
            o.period = @intCast(@divTrunc(step + fraction - 1, fraction));
        } else if (declared > 0) {
            o.kind = .irregular;
            o.period = @max(declared, o.drops.values[window - 1]);
        }
    }

    pub fn spare(o: *const Observation, drop: i32, remaining: i32) i32 {
        if (o.kind == .engine) {
            const rest = @mod(drop, o.period);
            return if (rest == 0) remaining else rest - o.period;
        }
        if (o.kind != .stepped) return remaining;
        const scaled = @as(i64, drop) * fraction;
        const rest = scaled - @divTrunc(scaled + fraction, o.scaled_step) * o.scaled_step;
        return if (@abs(rest) <= fraction) remaining else @intCast(@divFloor(rest - o.scaled_step, fraction));
    }
};

pub const Transfers = struct {
    samples: Samples = .{},
    previous: ?struct { play: u64, write: u64, tick: i64 } = null,
    elapsed: i64 = 0,
    unsupported: bool = false,
    quantum: i32 = 0,

    pub fn finished(t: *const Transfers) bool {
        return t.unsupported or t.quantum > 0;
    }

    pub fn reject(t: *Transfers) void {
        t.unsupported = true;
        t.quantum = 0;
    }

    pub fn observe(t: *Transfers, play: u64, write: u64, tick: i64, period_ticks: i64, stride: u32, buffer: i32) void {
        const bytes = @as(u64, @intCast(buffer)) * stride;
        if (bytes == 0 or period_ticks <= 0 or write % stride != 0) return t.reject();
        const lead = distance(play, write, bytes) orelse return t.reject();
        const last = t.previous;
        t.previous = .{ .play = play, .write = write, .tick = tick };
        const old = last orelse return;
        if (tick <= old.tick) return t.reject();
        const dt = tick - old.tick;
        t.elapsed +|= dt;
        if (t.elapsed > period_ticks * 2 * window) return t.reject();
        const advance = distance(old.write, write, bytes) orelse return t.reject();
        const played = distance(old.play, play, bytes) orelse return t.reject();
        if (dt > period_ticks or advance == 0 or played == 0 or lead == 0) return;
        if (t.samples.push(@intCast(advance / stride))) {
            const step = t.samples.typical() orelse return t.reject();
            t.quantum = @intCast(@divTrunc(step + fraction - 1, fraction));
        }
    }

    fn distance(from: u64, to: u64, capacity: u64) ?u64 {
        if (to >= from) return if (to - from <= capacity) to - from else null;
        if (from >= capacity or from - to <= capacity / 2) return null;
        return capacity - from + to;
    }
};

pub const Policy = struct {
    buffer: i32,
    period: i32,
    server: i32,
    exclusive: bool,
    transfer: i32,
    hidden_latency: i32,

    pub fn reserve(p: Policy) i32 {
        const consumption = @max(p.period, p.transfer, p.hidden_latency);
        const uncertainty = if (p.exclusive) p.period else 0;
        return @min(p.buffer, consumption +| uncertainty);
    }

    pub fn target(p: Policy, lateness: i32) i32 {
        return @min(p.buffer, p.reserve() +| @max(lateness, p.server));
    }
};

pub const Recovery = struct {
    last_level: i32 = -1,
    since: i64 = 0,
    proven: i32 = 0,
    progress: i32 = 0,
    floor: i32 = 0,
    attempts: u32 = 0,

    pub fn begin(r: *Recovery) void {
        r.last_level = -1;
        r.progress = 0;
    }

    pub fn advanced(r: *Recovery, cap: i32, drop: i32, buffer: i32) void {
        r.progress +|= drop;
        if (r.progress >= buffer) r.proven = cap;
    }

    pub fn stalled(r: *Recovery, real: i32, at: i64, timeout: i64) bool {
        if (r.last_level < 0 or real < r.last_level) r.since = at;
        r.last_level = real;
        return at - r.since > timeout;
    }

    pub fn recover(r: *Recovery, cap: i32, real: i32, automatic: i32, buffer: i32) i32 {
        const failed = @max(cap, real);
        const next = if (r.attempts == 0 and r.proven > failed) r.proven else if (r.attempts < 2 and automatic > failed) automatic else buffer;
        r.attempts += 1;
        r.floor = next;
        r.begin();
        return next;
    }
};

test "smooth exclusive output reserves stream latency plus one period before scheduling jitter" {
    var policy = Policy{ .buffer = 3840, .period = 480, .server = 96, .exclusive = true, .transfer = 0, .hidden_latency = 960 };
    try std.testing.expectEqual(1536, policy.target(0));
    try std.testing.expectEqual(1632, policy.target(192));
    policy.buffer = 1024;
    try std.testing.expectEqual(1024, policy.target(0));
    policy.hidden_latency = 0;
    policy.period = 342;
    try std.testing.expectEqual(780, policy.target(0));
    policy.exclusive = false;
    try std.testing.expectEqual(438, policy.target(0));
}

test "probe writes do not count as playback progress but a draining device resets the timer" {
    var recovery = Recovery{};
    const timeout = stallFrames(480, 1536, 3840);
    try std.testing.expect(!recovery.stalled(2944, 0, timeout));
    try std.testing.expect(!recovery.stalled(2945, 480, timeout));
    try std.testing.expect(!recovery.stalled(2946, 960, timeout));
    try std.testing.expect(recovery.stalled(2946, 961, timeout));
    try std.testing.expect(!recovery.stalled(2466, 962, timeout));
    try std.testing.expect(!recovery.stalled(2466, 1922, timeout));
}

test "a full stream has two buffer durations to resume before reopening" {
    var recovery = Recovery{};
    const timeout = stallFrames(480, 3840, 3840);
    try std.testing.expect(!recovery.stalled(3840, 0, timeout));
    try std.testing.expect(!recovery.stalled(3840, 7680, timeout));
    try std.testing.expect(recovery.stalled(3840, 7681, timeout));
    recovery.begin();
    try std.testing.expect(!recovery.stalled(3840, 7682, timeout));
}
