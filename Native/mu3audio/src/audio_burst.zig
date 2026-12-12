const std = @import("std");
const w32 = @import("win32");
const queue = @import("audio_queue.zig");

const k32 = w32.kernel32;
const foundation = w32.foundation;
const threading = w32.system.threading;
const fs = w32.storage.file_system;
const audio = w32.media.audio;
const HANDLE = foundation.HANDLE;
const HRESULT = w32.zig.HRESULT;

pub const Reason = enum(u32) {
    driving = 0,
    not_started = 1,
    stream_not_event_driven = 2,
    unknown_sound_library = 3,
    server_not_found = 4,
    no_engine_signal = 5,
    late = 6,
    queue_not_ready = 7,
};

const Policy = struct {
    const spare_frames = 16;
};

const cri = struct {
    const sha256 = "0f5bd78f19674e78758f79b9a8de459af1016a1ab529c0a2306beb2b59401aba";
    const server_rva = 0x185FC8;
    const sleep_wait_rva = 0x85884;
    const sleep_wait_arg_rva = 0x185F40;
    const render_percent = 105;
    const render_align = 32;
    const extra_burst_passes = 2;
};

const us_per_second = 1_000_000;
const hundred_ns_per_second = 10_000_000;
const percent = 100;
const signal_lock_count = 32;
const missed_signal_periods = 2;
const period_tolerance_divisor = 4;
const period_smoothing = 16;
const grid_tracking = 32;
const timer_all_access = 0x1F0003;
const max_path = 1024;
const late_period_divisor = 2;
const lead_bins = 512;

const Server = extern struct {
    process: ?*const fn (?*anyopaque) callconv(.c) i32,
    process_arg: ?*anyopaque,
    wait: ?*const fn (?*anyopaque) callconv(.c) void,
    wait_arg: ?*anyopaque,
};

const Phase = enum { between, take, burst };

const Worst = struct {
    seconds: [lead_bins + 2]u32 = @splat(0),
    pending: ?usize = null,

    fn note(w: *Worst, ticks: i64) void {
        const limit = @max(1, leadLimit());
        const step: usize = if (ticks > limit) lead_bins + 1 else @intCast(@divTrunc(@max(0, ticks) * lead_bins + limit - 1, limit));
        w.pending = @max(w.pending orelse 0, step);
    }

    fn close(w: *Worst) void {
        w.seconds[w.pending orelse 0] += 1;
        w.pending = null;
    }

    fn covered(w: *const Worst, allowed: u64) i64 {
        const bin: i64 = @intCast(queue.coveredLevel(&w.seconds, allowed, w.pending));
        return @divTrunc(bin * leadLimit() + lead_bins - 1, lead_bins);
    }
};

const Burst = struct {
    lead: i64 = 0,
    end: i64 = 0,
    last_pass: i64 = 0,
    took: i64 = 0,
    complete: bool = false,
};

pub const Summary = extern struct {
    worst_late_us: u32 = 0,
    worst_took_us: u32 = 0,
    least_left_us: i32 = 0,
    short_pulls: u32 = 0,
};

pub const Handover = extern struct {
    count: u32 = 0,
    passes: u32 = 0,
    took_us: u32 = 0,
    longest_pass_us: u32 = 0,
    queued_frames: i32 = 0,
};

var qpc_per_second: i64 = 0;
var signal: ?HANDLE = null;
var timer: ?HANDLE = null;
var signal_thread: ?std.Thread = null;
var stream_reason: std.atomic.Value(u32) = .init(@intFromEnum(Reason.not_started));
var sticky_reason: std.atomic.Value(u32) = .init(@intFromEnum(Reason.driving));
var installed = false;
var original_wait: ?*const fn (?*anyopaque) callconv(.c) void = null;

var signals: std.atomic.Value(u32) = .init(0);
var last_signal: std.atomic.Value(i64) = .init(0);
var grid: std.atomic.Value(i64) = .init(0);
var period_qpc: std.atomic.Value(i64) = .init(0);
var expected_period: std.atomic.Value(i64) = .init(0);
var generation: std.atomic.Value(u32) = .init(0);
var driving_generation: u32 = 0;

var engaged: std.atomic.Value(bool) = .init(false);
var current: std.atomic.Value(u32) = .init(@intFromEnum(Reason.not_started));
var in_chart: std.atomic.Value(bool) = .init(false);
var room_open: std.atomic.Value(bool) = .init(false);
var level: std.atomic.Value(i32) = .init(0);
var lead_now: std.atomic.Value(i64) = .init(0);

var stats_lock: threading.RTL_SRWLOCK = .{ .Ptr = null };
var lateness: Worst = .{};
var duration: Worst = .{};
var prediction_error: Worst = .{};
var prior_chart = false;
var chart_seconds: u64 = 0;
var second: i64 = 0;
var chart: Summary = .{};
var handover: Handover = .{};

var target: i32 = 0;
var reserve: i32 = 0;
var burst_pass_limit: u32 = 0;
var step_qpc: i64 = 0;

var phase: Phase = .between;
var pull: i64 = 0;
var due: i64 = 0;
var woke: i64 = 0;
var burst_passes: u32 = 0;
var pass_started: i64 = 0;
var previous_pass_started: i64 = 0;
var cut: ?i64 = null;
var last: Burst = .{};
var was_engaged = false;
var leaving_since: ?i64 = null;
var leaving_pass: i64 = 0;
var leaving: Handover = .{};

fn now() i64 {
    var v: foundation.LARGE_INTEGER = .{ .QuadPart = 0 };
    _ = k32.QueryPerformanceCounter(&v);
    return v.QuadPart;
}

fn qpcToUs(ticks: i64) i64 {
    return @divTrunc(ticks * us_per_second, qpc_per_second);
}

pub fn prepare(qpc_frequency: i64) bool {
    qpc_per_second = qpc_frequency;
    signal = k32.CreateEventW(null, 0, 0, null);
    timer = k32.CreateWaitableTimerExW(null, null, threading.CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, timer_all_access);
    return signal != null and timer != null;
}

pub fn initializeFlags(flags: u32) u32 {
    return if (signal == null) flags else flags | audio.AUDCLNT_STREAMFLAGS_EVENTCALLBACK;
}

pub fn streamOpened(client: *const audio.IAudioClient) void {
    if (client.SetEventHandle(signal).failed) {
        stream_reason.store(@intFromEnum(Reason.stream_not_event_driven), .release);
        return;
    }
    stream_reason.store(@intFromEnum(Reason.driving), .release);
    if (signal_thread == null) signal_thread = std.Thread.spawn(.{}, watchSignal, .{}) catch null;
    if (signal_thread == null) stream_reason.store(@intFromEnum(Reason.no_engine_signal), .release);
}

pub fn streamNotEventDriven() void {
    stream_reason.store(@intFromEnum(Reason.stream_not_event_driven), .release);
}

pub fn resetStream(period: i32, rate: i32) void {
    k32.AcquireSRWLockExclusive(&stats_lock);
    defer k32.ReleaseSRWLockExclusive(&stats_lock);
    engaged.store(false, .release);
    in_chart.store(false, .release);
    room_open.store(false, .release);
    current.store(@intFromEnum(Reason.queue_not_ready), .release);
    if (sticky_reason.load(.acquire) == @intFromEnum(Reason.late)) sticky_reason.store(@intFromEnum(Reason.driving), .release);
    signals.store(0, .release);
    last_signal.store(0, .release);
    const nominal = @divTrunc(@as(i64, period) * qpc_per_second, rate);
    expected_period.store(nominal, .release);
    period_qpc.store(nominal, .release);
    lateness = .{};
    duration = .{};
    prediction_error = .{};
    second = 0;
    chart_seconds = 0;
    prior_chart = false;
    _ = generation.fetchAdd(1, .release);
}

fn watchSignal() void {
    _ = k32.SetThreadPriority(k32.GetCurrentThread(), threading.THREAD_PRIORITY_TIME_CRITICAL);
    while (true) {
        if (k32.WaitForSingleObject(signal, std.math.maxInt(u32)) != foundation.WAIT_OBJECT_0) continue;
        const t = now();
        k32.AcquireSRWLockExclusive(&stats_lock);
        defer k32.ReleaseSRWLockExclusive(&stats_lock);
        const nominal = expected_period.load(.acquire);
        if (nominal == 0) continue;
        const previous = last_signal.load(.acquire);
        const interval = t - previous;
        if (previous == 0 or @abs(interval - nominal) >= @divTrunc(nominal, period_tolerance_divisor)) {
            signals.store(0, .release);
            period_qpc.store(nominal, .release);
            grid.store(t, .release);
        } else {
            const period = period_qpc.load(.acquire);
            const predicted = grid.load(.acquire) + period;
            if (engaged.load(.acquire)) prediction_error.note(predicted - t);
            grid.store(if (t < predicted) t else predicted + @divTrunc(t - predicted, grid_tracking), .release);
            period_qpc.store(period + @divTrunc(interval - period, period_smoothing), .release);
        }
        last_signal.store(t, .release);
        _ = signals.fetchAdd(1, .acq_rel);
    }
}

fn knownLibrary(module: foundation.HINSTANCE) bool {
    var path: [max_path:0]u16 = undefined;
    const length = k32.GetModuleFileNameW(module, &path, max_path);
    if (length == 0 or length >= max_path) return false;
    path[length] = 0;
    const file = k32.CreateFileW(&path, fs.FILE_GENERIC_READ, fs.FILE_SHARE_READ, null, fs.OPEN_EXISTING, fs.FILE_ATTRIBUTE_NORMAL, null);
    if (file == foundation.INVALID_HANDLE_VALUE) return false;
    defer _ = k32.CloseHandle(file);
    var size: foundation.LARGE_INTEGER = .{ .QuadPart = 0 };
    if (k32.GetFileSizeEx(file, &size) == 0 or size.QuadPart <= 0 or size.QuadPart > std.math.maxInt(u32)) return false;
    const bytes = std.heap.page_allocator.alloc(u8, @intCast(size.QuadPart)) catch return false;
    defer std.heap.page_allocator.free(bytes);
    var read: u32 = 0;
    if (k32.ReadFile(file, bytes.ptr, @intCast(bytes.len), &read, null) == 0 or read != bytes.len) return false;
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    var expected: [digest.len]u8 = undefined;
    _ = std.fmt.hexToBytes(&expected, cri.sha256) catch return false;
    return std.mem.eql(u8, &digest, &expected);
}

fn install() Reason {
    const module = k32.GetModuleHandleW(std.unicode.utf8ToUtf16LeStringLiteral("cri_ware_unity.dll")) orelse return .server_not_found;
    if (!knownLibrary(module)) return .unknown_sound_library;
    const base = @intFromPtr(module);
    const server = @as(*const ?*Server, @ptrFromInt(base + cri.server_rva)).* orelse return .server_not_found;
    if (server.process == null or
        @intFromPtr(server.wait) != base + cri.sleep_wait_rva or
        @intFromPtr(server.wait_arg) != base + cri.sleep_wait_arg_rva) return .server_not_found;
    original_wait = server.wait;
    @atomicStore(?*const fn (?*anyopaque) callconv(.c) void, &server.wait, &driveWait, .release);
    return .driving;
}

fn locked(at: i64) bool {
    return signals.load(.acquire) >= signal_lock_count and period_qpc.load(.acquire) != 0 and
        at - last_signal.load(.acquire) < expected_period.load(.acquire) * missed_signal_periods;
}

pub fn renderFrames(rate: i32, steps: i32) i32 {
    const raw = @divTrunc(rate * cri.render_percent, steps * percent);
    return (raw + cri.render_align - 1) & -@as(i32, cri.render_align);
}

pub fn engage(period: i32, rate: i32, steps: i32, buffer: i32) Reason {
    if (period <= 0 or @as(i64, period) + @max(Policy.spare_frames, @divTrunc(rate + steps - 1, steps)) > buffer) {
        current.store(@intFromEnum(Reason.queue_not_ready), .release);
        return .queue_not_ready;
    }
    target = period + Policy.spare_frames;
    reserve = period + @divTrunc(rate + steps - 1, steps);
    burst_pass_limit = @intCast(std.math.divCeil(i32, target, renderFrames(rate, steps)) catch 1);
    burst_pass_limit += cri.extra_burst_passes;
    step_qpc = @divTrunc(qpc_per_second, steps);
    k32.AcquireSRWLockExclusive(&stats_lock);
    second = 0;
    chart = .{ .least_left_us = std.math.maxInt(i32) };
    lead_now.store(chartStartLead(), .release);
    k32.ReleaseSRWLockExclusive(&stats_lock);
    last = .{};
    cut = null;
    in_chart.store(true, .release);
    const result = if (lead_now.load(.acquire) > leadLimit()) Reason.late else start();
    current.store(@intFromEnum(result), .release);
    return result;
}

fn start() Reason {
    const sticky: Reason = @enumFromInt(sticky_reason.load(.acquire));
    if (sticky != .driving) return sticky;
    const stream: Reason = @enumFromInt(stream_reason.load(.acquire));
    if (stream != .driving) return stream;
    if (!locked(now())) return .no_engine_signal;
    if (!installed) {
        const result = install();
        if (result != .driving) {
            sticky_reason.store(@intFromEnum(result), .release);
            return result;
        }
        installed = true;
    }
    engaged.store(true, .release);
    return .driving;
}

pub fn disengage() void {
    in_chart.store(false, .release);
    engaged.store(false, .release);
    room_open.store(false, .release);
    k32.AcquireSRWLockExclusive(&stats_lock);
    defer k32.ReleaseSRWLockExclusive(&stats_lock);
    if (second != 0) closeSecond();
    prior_chart = chart_seconds > 0 and chart.short_pulls == 0 and currentReason() == .driving;
    second = 0;
}

pub fn summary(out: *Summary) void {
    k32.AcquireSRWLockExclusive(&stats_lock);
    defer k32.ReleaseSRWLockExclusive(&stats_lock);
    out.* = chart;
}

pub fn handovers(out: *Handover) void {
    k32.AcquireSRWLockExclusive(&stats_lock);
    defer k32.ReleaseSRWLockExclusive(&stats_lock);
    out.* = handover;
}

pub fn driving() bool {
    return engaged.load(.acquire);
}

pub fn currentReason() Reason {
    return @enumFromInt(current.load(.acquire));
}

pub fn leadUs() u32 {
    if (qpc_per_second == 0) return 0;
    return @intCast(qpcToUs(lead_now.load(.acquire)));
}

pub fn targetFrames() i32 {
    return target;
}

pub fn report(real: u32, buffer: i32) ?u32 {
    if (!engaged.load(.acquire)) return null;
    if (real == 0) return 0;
    const allowed: i32 = if (room_open.load(.acquire)) target else 0;
    if (@as(i32, @intCast(real)) >= allowed) return @intCast(buffer);
    return @intCast(@as(i32, @intCast(real)) + buffer - allowed);
}

pub fn observeLevel(frames: i32) void {
    level.store(frames, .release);
}

pub fn shortPull() void {
    k32.AcquireSRWLockExclusive(&stats_lock);
    defer k32.ReleaseSRWLockExclusive(&stats_lock);
    chart.short_pulls += 1;
    switch (phase) {
        .between => if (last.complete) {
            lateness.note(last.lead + (last.end - last.last_pass) - last.took);
            raise();
        },
        .take => cut = @min(cut orelse pass_started, pass_started),
        .burst => cut = @min(cut orelse previous_pass_started, previous_pass_started),
    }
}

fn measuredLead() i64 {
    const allowed = queue.allowedDropouts(chart_seconds);
    return lateness.covered(allowed) + duration.covered(allowed) + prediction_error.covered(allowed);
}

fn leadLimit() i64 {
    return @divTrunc(expected_period.load(.acquire), late_period_divisor);
}

fn chartStartLead() i64 {
    const measured = measuredLead();
    return if (prior_chart) @max(measured, @min(step_qpc, leadLimit())) else leadLimit();
}

fn raise() void {
    const measured = measuredLead();
    if (measured > leadLimit()) {
        drop(.late, true);
        return;
    }
    if (measured > lead_now.load(.acquire)) lead_now.store(measured, .release);
}

fn closeSecond() void {
    lateness.close();
    duration.close();
    prediction_error.close();
    chart_seconds += 1;
}

fn tickSecond(at: i64) void {
    const now_second = @divTrunc(at, qpc_per_second);
    if (second == 0) second = now_second;
    while (second < now_second) : (second += 1) closeSecond();
}

fn microseconds(ticks: i64) i64 {
    return std.math.clamp(qpcToUs(ticks), std.math.minInt(i32), std.math.maxInt(i32));
}

fn drop(reason: Reason, for_session: bool) void {
    current.store(@intFromEnum(reason), .release);
    if (for_session) sticky_reason.store(@intFromEnum(reason), .release);
    engaged.store(false, .release);
    room_open.store(false, .release);
}

fn sleepUntil(at: i64) void {
    while (true) {
        const remaining = at - now();
        if (remaining <= 0) return;
        const ticks: i64 = @max(1, @divTrunc(remaining * hundred_ns_per_second, qpc_per_second));
        var relative: foundation.LARGE_INTEGER = .{ .QuadPart = -ticks };
        _ = k32.SetWaitableTimerEx(timer, &relative, 0, null, null, null, 0);
        _ = k32.WaitForSingleObject(timer, std.math.maxInt(u32));
    }
}

fn startPass(at: i64) void {
    previous_pass_started = pass_started;
    pass_started = at;
}

fn nextPull(after: i64, lead: i64, period: i64) i64 {
    const anchor = grid.load(.acquire);
    var p = anchor + @divFloor(after - anchor, period) * period;
    while (p - lead <= after) p += period;
    return p;
}

fn closeBurst(at: i64) void {
    room_open.store(false, .release);
    const lead = lead_now.load(.acquire);
    const late = woke - due;
    const took = at - woke;
    k32.AcquireSRWLockExclusive(&stats_lock);
    tickSecond(at);
    lateness.note(late);
    if (cut) |bound| lateness.note(lead + (at - bound) - took);
    duration.note(took);
    chart.worst_late_us = @intCast(@max(chart.worst_late_us, @max(0, microseconds(late))));
    chart.worst_took_us = @intCast(@max(chart.worst_took_us, @max(0, microseconds(took))));
    chart.least_left_us = @intCast(@min(chart.least_left_us, microseconds(pull - at)));
    raise();
    k32.ReleaseSRWLockExclusive(&stats_lock);
    last = .{ .lead = lead, .end = at, .last_pass = pass_started, .took = took, .complete = level.load(.acquire) >= target };
    cut = null;
    phase = .between;
    pull = 0;
}

fn handBack(at: i64) bool {
    if (was_engaged) {
        was_engaged = false;
        phase = .between;
        pull = 0;
        room_open.store(false, .release);
        level.store(-1, .release);
        leaving_since = at;
        leaving = .{};
    } else if (leaving_since == null) return false;
    if (leaving.passes > 0) leaving.longest_pass_us = @max(leaving.longest_pass_us, @as(u32, @intCast(@max(0, microseconds(at - leaving_pass)))));
    leaving_pass = at;
    const queued = level.load(.acquire);
    if (queued < reserve) {
        leaving.passes += 1;
        return true;
    }
    leaving.took_us = @intCast(@max(0, microseconds(at - leaving_since.?)));
    leaving.queued_frames = queued;
    leaving_since = null;
    k32.AcquireSRWLockExclusive(&stats_lock);
    defer k32.ReleaseSRWLockExclusive(&stats_lock);
    leaving.count = handover.count + 1;
    handover = leaving;
    return false;
}

fn driveWait(arg: ?*anyopaque) callconv(.c) void {
    const at = now();
    const stream = generation.load(.acquire);
    if (stream != driving_generation) {
        driving_generation = stream;
        was_engaged = false;
        leaving_since = null;
        phase = .between;
        pull = 0;
    }
    if (engaged.load(.acquire) and !locked(at)) drop(.no_engine_signal, false);
    if (!engaged.load(.acquire)) {
        if (handBack(at)) {
            startPass(at);
            return;
        }
        if (!in_chart.load(.acquire) or currentReason() != .no_engine_signal or !locked(at)) {
            original_wait.?(arg);
            return;
        }
        k32.AcquireSRWLockExclusive(&stats_lock);
        const lead = @max(lead_now.load(.acquire), chartStartLead());
        const can_resume = in_chart.load(.acquire) and locked(at) and lead <= leadLimit();
        if (can_resume) {
            lead_now.store(lead, .release);
            current.store(@intFromEnum(Reason.driving), .release);
            engaged.store(true, .release);
        }
        k32.ReleaseSRWLockExclusive(&stats_lock);
        if (!can_resume) {
            original_wait.?(arg);
            return;
        }
    }
    was_engaged = true;
    switch (phase) {
        .take => {
            phase = .burst;
            burst_passes = 0;
            level.store(-1, .release);
            room_open.store(true, .release);
            startPass(at);
            return;
        },
        .burst => {
            burst_passes += 1;
            if (level.load(.acquire) < target and burst_passes < burst_pass_limit) {
                startPass(at);
                return;
            }
            closeBurst(at);
            if (!engaged.load(.acquire)) {
                if (handBack(at)) {
                    startPass(at);
                    return;
                }
                original_wait.?(arg);
                return;
            }
        },
        .between => {},
    }
    const period = period_qpc.load(.acquire);
    if (period <= 0) {
        original_wait.?(arg);
        return;
    }
    const lead = lead_now.load(.acquire);
    if (pull == 0) pull = nextPull(at, lead, period);
    due = pull - lead;
    if (due - at > step_qpc) {
        sleepUntil(at + step_qpc);
        startPass(now());
        return;
    }
    sleepUntil(due);
    woke = now();
    startPass(woke);
    phase = .take;
}

pub const Mixing = extern struct {
    reason: u32,
    lead_us: u32,
};

pub fn mixing(out: *Mixing) void {
    out.* = .{ .reason = current.load(.acquire), .lead_us = leadUs() };
}
