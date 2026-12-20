const std = @import("std");
const builtin = @import("builtin");
const w32 = @import("win32");
const burst = @import("audio_burst.zig");
const audio_period = @import("audio_period.zig");
const hooks = @import("wasapi_hooks.zig");
const timing = @import("audio_timing.zig");

const audio = w32.media.audio;
const ole32 = w32.ole32;
const k32 = w32.kernel32;
const foundation = w32.foundation;
const HRESULT = w32.zig.HRESULT;

const AUDIO_QUEUE: i32 = 0x00080000;
pub const ERR_OK: i32 = 0;
pub const ERR_UNSUPPORTED: i32 = AUDIO_QUEUE | 1;
pub const ERR_ALREADY: i32 = AUDIO_QUEUE | 2;
pub const ERR_COM: i32 = AUDIO_QUEUE | 3;
pub const ERR_DEVICE: i32 = AUDIO_QUEUE | 4;
pub const ERR_ACTIVATE: i32 = AUDIO_QUEUE | 5;
pub const ERR_STEPS: i32 = AUDIO_QUEUE | 7;

pub const STATUS_NO_WRITER: u32 = 0;
pub const STATUS_NO_PERIOD: u32 = 1;
pub const STATUS_READY: u32 = 2;

const Policy = struct {
    const dropouts_per_hour = 1;
};

const seconds_per_hour = 3600;
const fallback_rate = 48000;
const ms_per_second = 1000;
const hundred_ns_per_second = 10_000_000;

pub const State = extern struct {
    status: u32,
    period: u32,
    period_hr: i32,
    queue: u32,
    rate: u32,
    chart_seconds: u32,
    excess: u32,
    burst: u32,
    lead_us: u32,
    exclusive: u32,
    rule: u32,
    smooth: u32,
    stalls: u32,
};

pub const Held = extern struct {
    queue: u32,
    rate: u32,
    stalls: u32,
};

const Client = hooks.Client;

var started: std.atomic.Value(bool) = .init(false);
var qpc_per_second: i64 = 0;
var steps_per_second: i32 = 0;
var exclusive_ms: i32 = 0;

pub fn setExclusiveMs(ms: u32) void {
    exclusive_ms = @intCast(@min(ms, std.math.maxInt(i32)));
}

var queue: Queue = .{};
var stall_pending: std.atomic.Value(bool) = .init(false);
var pending_stream: ?*const Client = null;
var pending_rate: u32 = 0;
var pending_stride: u32 = 0;

const Queue = struct {
    client: ?*const Client = null,
    writer: u32 = 0,
    opener: u32 = 0,
    foreign: u32 = 0,
    buffer: i32 = 0,
    rate: i32 = fallback_rate,
    period: i32 = 0,
    period_hr: i32 = 0,
    known: bool = false,
    after: i32 = 0,
    read: i32 = 0,
    cap: i32 = 0,
    filled: bool = false,
    chart: bool = false,
    second: i64 = 0,
    second_worst: ?i32 = null,
    chart_seconds: u32 = 0,
    worst_seconds: ?[]u32 = null,
    observation: timing.Observation = .{},
    transfers: timing.Transfers = .{},
    next_probe: i64 = 0,
    stride: u32 = 0,
    block: i32 = 0,
    latency: i32 = 0,
    recovery: timing.Recovery = .{},
    reopen_requested: bool = false,
    stalls: u32 = 0,
    last_write: i64 = 0,

    fn reset(q: *Queue, client: *const Client, buffer: i32, rate: i32, period: i32, period_hr: i32, block: i32) void {
        if (q.worst_seconds) |old| std.heap.page_allocator.free(old);
        const worst_seconds = std.heap.page_allocator.alloc(u32, @intCast(buffer + 1)) catch null;
        if (worst_seconds) |w| @memset(w, 0);
        const thread = k32.GetCurrentThreadId();
        q.* = .{
            .client = client,
            .opener = if (thread == q.writer) q.opener else thread,
            .writer = q.writer,
            .foreign = q.foreign,
            .buffer = buffer,
            .rate = rate,
            .period = if (worst_seconds == null) 0 else period,
            .period_hr = period_hr,
            .cap = buffer,
            .chart = q.chart,
            .worst_seconds = worst_seconds,
            .observation = timing.Observation.engine(period),
            .block = block,
        };
        if (q.chart and q.ready()) q.cap = q.chartQueue(null);
    }

    fn learnStep(q: *Queue, drop: i32) void {
        if (q.worst_seconds == null) return;
        q.observation.observe(drop, q.stepFrames(), q.block);
        q.period = q.observation.period;
        if (q.chart and q.ready()) q.cap = q.chartQueue(null);
    }

    fn policy(q: *const Queue) timing.Policy {
        return .{
            .buffer = q.buffer,
            .period = q.period,
            .server = q.stepFrames(),
            .exclusive = q.exclusive(),
            .transfer = q.transfers.quantum,
            .hidden_latency = if (q.observation.kind == .smooth) q.latency else 0,
        };
    }

    fn periodTicks(q: *const Queue) i64 {
        return @divTrunc(@as(i64, q.period) * qpc_per_second, q.rate);
    }

    fn observeTransfers(q: *Queue, client: *const Client, at: i64) void {
        if (q.chart or q.stride == 0 or q.transfers.finished() or at < q.next_probe) return;
        q.next_probe = at + @divTrunc(qpc_per_second, steps_per_second);
        const position = hooks.transferPosition(client) orelse return q.transfers.reject();
        const end = now();
        if (position.TimerFrequency.QuadPart != qpc_per_second or position.TimeStamp1.QuadPart < at or
            position.TimeStamp2.QuadPart < position.TimeStamp1.QuadPart or position.TimeStamp2.QuadPart > end or end >= q.next_probe) return q.transfers.reject();
        q.transfers.observe(position.Position.PlayOffset, position.Position.WriteOffset, position.TimeStamp2.QuadPart, q.periodTicks(), q.stride, q.buffer);
    }

    fn ready(q: *const Queue) bool {
        return q.client != null and q.writer != 0 and q.period != 0;
    }

    fn stepFrames(q: *const Queue) i32 {
        return @divTrunc(q.rate + steps_per_second - 1, steps_per_second);
    }

    fn exclusive(q: *const Queue) bool {
        return q.client != null and hooks.isExclusive(q.client.?);
    }

    fn ruleQueue(q: *const Queue, pending: ?i32) i32 {
        const covered: i32 = @intCast(coveredLevel(q.worst_seconds.?, allowedDropouts(q.chart_seconds), if (pending) |p| @intCast(p) else null));
        return q.policy().target(covered);
    }

    fn chartQueue(q: *const Queue, pending: ?i32) i32 {
        if (!q.exclusive()) return q.ruleQueue(pending);
        const asked = if (exclusive_ms > 0)
            @min(std.math.divCeil(i64, @as(i64, exclusive_ms) * q.rate, ms_per_second) catch unreachable, q.buffer)
        else
            q.ruleQueue(pending);
        return @intCast(@max(asked, q.recovery.floor));
    }

    fn guardStall(q: *Queue, real: i32, at: i64) void {
        if (!q.chart or !q.ready() or !q.exclusive() or real < q.cap or q.reopen_requested) {
            q.recovery.last_level = -1;
            return;
        }
        const frames = timing.stallFrames(q.period, q.cap, q.buffer);
        if (!q.recovery.stalled(real, at, @divTrunc(frames * qpc_per_second, q.rate))) return;
        if (q.cap == q.buffer) {
            if (hooks.exclusive) |e| {
                q.reopen_requested = true;
                e.invalidated(q.client.?);
            }
            return;
        }
        q.cap = q.recovery.recover(q.cap, real, q.ruleQueue(q.second_worst), q.buffer);
        q.filled = false;
        q.stalls += 1;
        stall_pending.store(true, .release);
    }

    fn clampShortfall(q: *const Queue, shortfall: i32) i32 {
        return std.math.clamp(shortfall, 0, q.buffer);
    }

    fn closeSecond(q: *Queue) void {
        const worst = q.second_worst orelse 0;
        q.worst_seconds.?[@intCast(q.clampShortfall(worst))] += 1;
        q.chart_seconds += 1;
        q.second_worst = null;
    }

    fn tick(q: *Queue, at: i64) void {
        if (!q.chart or !q.ready()) return;
        const second = @divTrunc(at, qpc_per_second);
        if (q.second == 0 or burst.driving()) {
            q.second = second;
            q.second_worst = null;
            return;
        }
        while (q.second < second) {
            q.second += 1;
            q.closeSecond();
        }
    }

    fn setChart(q: *Queue, playing: bool) void {
        if (q.chart == playing) return;
        q.recovery.begin();
        q.chart = playing;
        stall_pending.store(false, .release);
        if (!q.ready()) return;
        if (playing) {
            q.second = 0;
            q.second_worst = null;
            q.stalls = 0;
            q.cap = q.chartQueue(null);
        } else {
            if (q.second_worst != null) q.closeSecond();
            q.cap = q.buffer;
        }
        q.filled = false;
    }

    fn pulled(q: *Queue, drop: i32, clean_spare: i32) void {
        if (q.period == 0 and q.exclusive()) return q.learnStep(drop);
        if (!q.chart or !q.ready()) return;
        const spare = q.observation.spare(drop, clean_spare);
        if (burst.driving()) {
            if (spare < 0) burst.shortPull();
            return;
        }
        if (!q.filled and spare > 0) return;
        const continuous = q.observation.kind == .smooth or q.observation.kind == .irregular;
        const shortfall = q.clampShortfall(if (continuous) q.cap - spare else q.cap - q.period - spare);
        q.second_worst = @max(q.second_worst orelse 0, shortfall);
        if (spare > 0 or (!continuous and spare == 0)) {
            if (q.exclusive() and spare > 0) q.recovery.advanced(q.cap, drop, q.buffer);
            return;
        }
        const wanted = if (q.exclusive()) q.recovery.recover(q.cap, 0, q.ruleQueue(q.second_worst), q.buffer) else q.chartQueue(q.second_worst.?);
        if (wanted > q.cap) {
            q.cap = wanted;
            q.filled = false;
        }
    }

    fn observeRead(q: *Queue, real: i32, at: i64) void {
        q.guardStall(real, at);
        if (q.known and q.after > real) q.pulled(q.after - real, real);
        q.after = real;
        q.read = real;
        q.known = true;
        if (real >= q.cap) q.filled = true;
    }

    fn observeWrite(q: *Queue, frames: i32, real_after: i32) void {
        const expected = q.read + frames;
        if (expected > real_after) q.pulled(expected - real_after, q.read - (expected - real_after));
        q.after = real_after;
        q.read = real_after;
        if (real_after >= q.cap) q.filled = true;
    }

    fn observeOtherWrite(q: *Queue, frames: i32) void {
        if (!q.known) return;
        q.after += frames;
        q.read += frames;
        if (q.after >= q.cap) q.filled = true;
    }

    fn smoothPadding(q: *const Queue, real: i32, at: i64) ?u32 {
        if (q.observation.kind != .smooth) return null;
        const elapsed = at - q.last_write;
        if (real >= q.cap and real < q.buffer and elapsed >= q.periodTicks()) return @intCast(q.buffer - 1);
        if (elapsed >= @divTrunc(qpc_per_second, steps_per_second) or real < q.policy().reserve()) return null;
        const room = q.cap - real;
        return if (room > 0 and room < q.stepFrames()) @intCast(q.buffer) else null;
    }

    fn report(q: *const Queue, real: u32) u32 {
        if (real == 0 or q.cap >= q.buffer) return real;
        const raised: i64 = @as(i64, real) + q.buffer - q.cap;
        return @intCast(@min(raised, q.buffer));
    }
};

pub fn allowedDropouts(chart_seconds: u64) u64 {
    return @as(u64, Policy.dropouts_per_hour) * chart_seconds / seconds_per_hour;
}

pub fn coveredLevel(seconds: []const u32, allowed: u64, pending: ?usize) usize {
    var exceeded: u64 = 0;
    var level = seconds.len - 1;
    while (level > 0) : (level -= 1) {
        exceeded += seconds[level];
        if (pending) |p| {
            if (p == level) exceeded += 1;
        }
        if (exceeded > allowed) return level;
    }
    return 0;
}

fn now() i64 {
    var v: foundation.LARGE_INTEGER = .{ .QuadPart = 0 };
    _ = k32.QueryPerformanceCounter(&v);
    return v.QuadPart;
}

fn enginePeriod(client: *const Client, period: *i32) HRESULT {
    var raw: *anyopaque = undefined;
    const hr = client.IUnknown.QueryInterface(audio.IID_IAudioClient3, @ptrCast(&raw));
    if (hr.failed) return hr;
    const client3: *audio.IAudioClient3 = @ptrCast(@alignCast(raw));
    defer _ = client3.IUnknown.Release();
    var format: ?*audio.WAVEFORMATEX = null;
    var frames: u32 = 0;
    const read = client3.GetCurrentSharedModeEnginePeriod(&format, &frames);
    if (format) |f| ole32.CoTaskMemFree(f);
    if (!read.failed and frames <= std.math.maxInt(i32)) period.* = @intCast(frames);
    return read;
}

fn durationFrames(duration: i64, rate: i32) i32 {
    if (duration <= 0 or duration > @divTrunc(@as(i64, std.math.maxInt(i64)), rate)) return 0;
    const frames = std.math.divCeil(i64, duration * rate, hundred_ns_per_second) catch return 0;
    return std.math.cast(i32, frames) orelse 0;
}

fn devicePeriod(client: *const Client, rate: i32, block: *i32) HRESULT {
    var default: i64 = 0;
    var minimum: i64 = 0;
    const read = client.GetDevicePeriod(&default, &minimum);
    if (!read.failed) block.* = durationFrames(default, rate);
    return read;
}

fn adopt(client: *const Client, stream_rate: u32) void {
    var buffer: u32 = 0;
    const size_hr = hooks.bufferFrames(client, &buffer);
    var rate: i32 = 0;
    if (stream_rate != 0) {
        rate = std.math.cast(i32, stream_rate) orelse 0;
    } else {
        var mix: ?*audio.WAVEFORMATEX = null;
        if (!client.GetMixFormat(&mix).failed and mix != null) {
            rate = std.math.cast(i32, mix.?.nSamplesPerSec) orelse 0;
            ole32.CoTaskMemFree(mix);
        }
    }
    if (size_hr.failed or buffer == 0 or buffer >= std.math.maxInt(i32) or rate <= 0) {
        queue.reset(client, 0, fallback_rate, 0, @bitCast(if (size_hr.failed) size_hr else foundation.E_FAIL), 0);
        burst.resetStream(0, fallback_rate);
        return;
    }
    var period: i32 = 0;
    var block: i32 = 0;
    const period_hr = if (hooks.isExclusive(client)) devicePeriod(client, rate, &block) else enginePeriod(client, &period);
    if (period > buffer) period = 0;
    queue.reset(client, @intCast(buffer), rate, period, @bitCast(period_hr), block);
    if (block > 0) {
        var latency: i64 = 0;
        if (!client.GetStreamLatency(&latency).failed) queue.latency = durationFrames(latency, rate);
    }
    burst.resetStream(period, rate);
}

fn exclusiveRequested() void {
    audio_period.standDown();
}

fn openShared(client: *const Client, open: hooks.Open) HRESULT {
    audio_period.resumeAfterStandDown();
    var eventful = open;
    eventful.flags = burst.initializeFlags(open.flags);
    const hr = hooks.initializeShared(client, eventful);
    if (hr.failed) {
        burst.streamNotEventDriven();
        return hooks.initializeShared(client, open);
    }
    burst.streamOpened(client);
    return hr;
}

fn opened(client: *const Client, is_exclusive: bool, rate: u32, stride: u32) void {
    if (is_exclusive) burst.streamNotEventDriven();
    hooks.lock();
    defer hooks.unlock();
    pending_stream = client;
    pending_stride = stride;
    pending_rate = if (is_exclusive) rate else 0;
}

fn padding(client: *const Client, real: u32) u32 {
    if (pending_stream == client) {
        adopt(client, pending_rate);
        queue.stride = pending_stride;
        pending_stream = null;
    } else if (queue.client != client) {
        adopt(client, 0);
    }
    if (queue.writer == k32.GetCurrentThreadId()) {
        const at = now();
        queue.tick(at);
        queue.observeRead(@intCast(real), at);
        burst.observeLevel(@intCast(real));
        if (queue.smoothPadding(@intCast(real), at)) |level| return level;
    }
    return burst.report(real, queue.buffer) orelse queue.report(real);
}

fn released(client: *const Client, frames: u32, padding_after: ?u32) void {
    if (queue.client != client) return;
    const thread = k32.GetCurrentThreadId();
    if (thread != queue.writer) {
        if (thread == queue.opener or thread == queue.foreign or !hooks.threadStartedByCri()) {
            queue.foreign = thread;
            queue.observeOtherWrite(@intCast(frames));
            return;
        }
        queue.writer = thread;
        queue.known = false;
        return;
    }
    if (!queue.known) return;
    if (queue.period > 0 and frames > 0 and queue.exclusive()) {
        const at = now();
        if (queue.observation.kind == .smooth) queue.last_write = at;
        queue.observeTransfers(client, at);
    }
    const real = padding_after orelse return;
    queue.observeWrite(@intCast(frames), @intCast(real));
    burst.observeLevel(@intCast(real));
}

pub fn start(steps: u32) i32 {
    if (builtin.os.tag != .windows) return ERR_UNSUPPORTED;
    if (steps == 0) return ERR_STEPS;
    if (started.swap(true, .acq_rel)) return ERR_ALREADY;
    steps_per_second = @intCast(steps);
    var frequency: foundation.LARGE_INTEGER = .{ .QuadPart = 0 };
    _ = k32.QueryPerformanceFrequency(&frequency);
    qpc_per_second = frequency.QuadPart;
    _ = burst.prepare(qpc_per_second);
    const installed = hooks.install();
    if (installed != hooks.ERR_OK) return installed;
    hooks.queue = .{
        .exclusive_requested = exclusiveRequested,
        .open_shared = openShared,
        .opened = opened,
        .padding = padding,
        .released = released,
    };
    return ERR_OK;
}

pub fn chart(playing: bool, out: *State) void {
    var reason = burst.Reason.driving;
    if (playing) {
        hooks.lock();
        queue.setChart(true);
        const ready = queue.ready();
        const period = queue.period;
        const rate = queue.rate;
        const buffer = queue.buffer;
        hooks.unlock();
        reason = if (ready) burst.engage(period, rate, steps_per_second, buffer) else .queue_not_ready;
    } else {
        reason = burst.currentReason();
        burst.disengage();
    }
    hooks.lock();
    defer hooks.unlock();
    const q = &queue;
    out.* = .{
        .status = if (q.client == null or q.writer == 0) STATUS_NO_WRITER else if (q.period == 0) STATUS_NO_PERIOD else STATUS_READY,
        .period = @intCast(q.period),
        .period_hr = q.period_hr,
        .queue = @intCast(q.cap),
        .exclusive = @intFromBool(q.exclusive()),
        .rate = @intCast(q.rate),
        .chart_seconds = q.chart_seconds,
        .excess = excessFrames(q),
        .burst = @intFromEnum(reason),
        .lead_us = burst.leadUs(),
        .rule = if (q.ready()) @intCast(q.ruleQueue(null)) else 0,
        .smooth = @intFromBool(q.observation.kind == .smooth or q.observation.kind == .irregular),
        .stalls = q.stalls,
    };
    if (!playing) q.setChart(false);
}

fn excessFrames(q: *const Queue) u32 {
    const cap = if (burst.driving()) burst.targetFrames() else q.cap;
    return if (q.known and q.after > cap) @intCast(q.after - cap) else 0;
}

pub fn excess() u32 {
    hooks.lock();
    defer hooks.unlock();
    return excessFrames(&queue);
}

pub fn held(out: *Held) void {
    if (!stall_pending.load(.acquire)) {
        out.* = .{ .queue = 0, .rate = 0, .stalls = 0 };
        return;
    }
    hooks.lock();
    defer hooks.unlock();
    out.* = .{ .queue = @intCast(queue.cap), .rate = @intCast(queue.rate), .stalls = queue.stalls };
}
