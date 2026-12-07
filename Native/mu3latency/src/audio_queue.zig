const std = @import("std");
const builtin = @import("builtin");
const w32 = @import("win32");
const burst = @import("audio_burst.zig");

const audio = w32.media.audio;
const com = w32.system.com;
const ole32 = w32.ole32;
const k32 = w32.kernel32;
const memory = w32.system.memory;
const foundation = w32.foundation;
const HRESULT = w32.zig.HRESULT;

const AUDIO_QUEUE: i32 = 0x00080000;
pub const ERR_OK: i32 = 0;
pub const ERR_UNSUPPORTED: i32 = AUDIO_QUEUE | 1;
pub const ERR_ALREADY: i32 = AUDIO_QUEUE | 2;
pub const ERR_COM: i32 = AUDIO_QUEUE | 3;
pub const ERR_DEVICE: i32 = AUDIO_QUEUE | 4;
pub const ERR_ACTIVATE: i32 = AUDIO_QUEUE | 5;
pub const ERR_PROTECT: i32 = AUDIO_QUEUE | 6;
pub const ERR_STEPS: i32 = AUDIO_QUEUE | 7;

pub const STATUS_NO_WRITER: u32 = 0;
pub const STATUS_NO_PERIOD: u32 = 1;
pub const STATUS_READY: u32 = 2;

const Policy = struct {
    const dropouts_per_hour = 1;
};

const seconds_per_hour = 3600;
const fallback_rate = 48000;
const thread_query_set_win32_start_address = 9;

const pe = struct {
    const new_header_field = 0x3C;
    const signature_size = 4;
    const file_header_size = 20;
    const optional_size_of_image_field = 56;
    const size_of_image_field = signature_size + file_header_size + optional_size_of_image_field;
};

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
};

extern "ntdll" fn NtQueryInformationThread(
    thread: ?foundation.HANDLE,
    class: i32,
    information: *anyopaque,
    length: u32,
    returned: ?*u32,
) callconv(.winapi) i32;

const Client = audio.IAudioClient;
const Render = audio.IAudioRenderClient;
const InitializeFn = @FieldType(Client.VTable, "Initialize");
const PaddingFn = @FieldType(Client.VTable, "GetCurrentPadding");
const BufferSizeFn = @FieldType(Client.VTable, "GetBufferSize");
const ReleaseFn = @FieldType(Render.VTable, "ReleaseBuffer");

var started: std.atomic.Value(bool) = .init(false);
var original_initialize: ?InitializeFn = null;
var original_padding: ?PaddingFn = null;
var original_buffer_size: ?BufferSizeFn = null;
var original_release: ?ReleaseFn = null;
var cri_base: usize = 0;
var cri_end: usize = 0;
var qpc_per_second: i64 = 0;
var steps_per_second: i32 = 0;

var lock: w32.system.threading.RTL_SRWLOCK = .{ .Ptr = null };
var queue: Queue = .{};

/// Engine pulls are inferred from drops in the real padding between CRI's own reads and writes.
/// A drop that is not a whole number of engine periods is a short pull: the engine got less than a period.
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

    fn reset(q: *Queue, client: *const Client, buffer: i32, rate: i32, period: i32, period_hr: i32) void {
        if (q.worst_seconds) |old| std.heap.page_allocator.free(old);
        const worst_seconds = std.heap.page_allocator.alloc(u32, @intCast(buffer + 1)) catch null;
        if (worst_seconds) |w| @memset(w, 0);
        q.* = .{
            .client = client,
            .opener = k32.GetCurrentThreadId(),
            .writer = if (q.writer == k32.GetCurrentThreadId()) 0 else q.writer,
            .foreign = q.foreign,
            .buffer = buffer,
            .rate = rate,
            .period = if (worst_seconds == null) 0 else period,
            .period_hr = period_hr,
            .cap = buffer,
            .chart = q.chart,
            .worst_seconds = worst_seconds,
        };
        if (q.chart and q.ready()) q.cap = q.chartQueue(null);
    }

    fn ready(q: *const Queue) bool {
        return q.client != null and q.writer != 0 and q.period != 0;
    }

    fn stepFrames(q: *const Queue) i32 {
        return @divTrunc(q.rate + steps_per_second - 1, steps_per_second);
    }

    fn chartQueue(q: *const Queue, pending: ?i32) i32 {
        const covered: i32 = @intCast(coveredLevel(q.worst_seconds.?, allowedDropouts(q.chart_seconds), if (pending) |p| @intCast(p) else null));
        return @min(q.period + @max(covered, q.stepFrames()), q.buffer);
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
        if (playing == q.chart) return;
        q.chart = playing;
        if (!q.ready()) return;
        if (playing) {
            q.second = 0;
            q.second_worst = null;
            q.cap = q.chartQueue(null);
        } else {
            if (q.second_worst != null) q.closeSecond();
            q.cap = q.buffer;
        }
        q.filled = false;
    }

    fn pulled(q: *Queue, drop: i32, clean_spare: i32) void {
        if (!q.chart or !q.ready()) return;
        const rest = @mod(drop, q.period);
        const spare = if (rest == 0) clean_spare else rest - q.period;
        if (burst.driving()) {
            if (spare < 0) burst.shortPull();
            return;
        }
        if (!q.filled and spare >= 0) return;
        const shortfall = q.clampShortfall(q.cap - q.period - spare);
        q.second_worst = @max(q.second_worst orelse 0, shortfall);
        if (spare >= 0) return;
        const wanted = q.chartQueue(q.second_worst.?);
        if (wanted > q.cap) {
            q.cap = wanted;
            q.filled = false;
        }
    }

    fn observeRead(q: *Queue, real: i32) void {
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

fn fromCri(address: usize) bool {
    if (cri_base == 0) {
        const module = k32.GetModuleHandleW(std.unicode.utf8ToUtf16LeStringLiteral("cri_ware_unity.dll")) orelse return false;
        const base = @intFromPtr(module);
        const nt = base + @as(*align(1) const u32, @ptrFromInt(base + pe.new_header_field)).*;
        cri_end = base + @as(*align(1) const u32, @ptrFromInt(nt + pe.size_of_image_field)).*;
        cri_base = base;
    }
    return address >= cri_base and address < cri_end;
}

fn threadStartedByCri() bool {
    var start_address: usize = 0;
    if (NtQueryInformationThread(k32.GetCurrentThread(), thread_query_set_win32_start_address, &start_address, @sizeOf(usize), null) < 0) return false;
    return fromCri(start_address);
}

fn protect(slot: anytype, value: @TypeOf(slot.*)) bool {
    var old: memory.PAGE_PROTECTION_FLAGS = undefined;
    if (k32.VirtualProtect(@ptrCast(slot), @sizeOf(@TypeOf(slot.*)), memory.PAGE_READWRITE, &old) == 0) return false;
    slot.* = value;
    _ = k32.VirtualProtect(@ptrCast(slot), @sizeOf(@TypeOf(slot.*)), old, &old);
    return true;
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
    if (!read.failed) period.* = @intCast(frames);
    return read;
}

fn adopt(client: *const Client) void {
    var buffer: u32 = 0;
    _ = original_buffer_size.?(client, &buffer);
    var rate: i32 = fallback_rate;
    var mix: ?*audio.WAVEFORMATEX = null;
    if (!client.GetMixFormat(&mix).failed) {
        rate = @intCast(mix.?.nSamplesPerSec);
        ole32.CoTaskMemFree(mix);
    }
    var period: i32 = 0;
    const period_hr = enginePeriod(client, &period);
    queue.reset(client, @intCast(buffer), rate, period, @bitCast(period_hr));
    var raw: *anyopaque = undefined;
    if (client.GetService(audio.IID_IAudioRenderClient, &raw).failed) return;
    const render: *const Render = @ptrCast(@alignCast(raw));
    defer _ = render.IUnknown.Release();
    const table: *Render.VTable = @constCast(render.vtable);
    if (table.ReleaseBuffer != &hookedRelease) {
        if (original_release == null) original_release = table.ReleaseBuffer;
        _ = protect(&table.ReleaseBuffer, &hookedRelease);
    }
}

fn hookedInitialize(
    client: *const Client,
    mode: audio.AUDCLNT_SHAREMODE,
    flags: u32,
    duration: i64,
    periodicity: i64,
    format: ?*const audio.WAVEFORMATEX,
    session: ?*const w32.zig.Guid,
) callconv(.winapi) HRESULT {
    if (mode != .SHARED or !fromCri(@returnAddress())) return original_initialize.?(client, mode, flags, duration, periodicity, format, session);
    const hr = original_initialize.?(client, mode, burst.initializeFlags(flags), duration, periodicity, format, session);
    if (hr.failed) {
        burst.streamNotEventDriven();
        return original_initialize.?(client, mode, flags, duration, periodicity, format, session);
    }
    burst.streamOpened(client);
    return hr;
}

fn hookedPadding(client: *const Client, padding: ?*u32) callconv(.winapi) HRESULT {
    if (!fromCri(@returnAddress())) return original_padding.?(client, padding);
    k32.AcquireSRWLockExclusive(&lock);
    defer k32.ReleaseSRWLockExclusive(&lock);
    const hr = original_padding.?(client, padding);
    if (hr.failed or padding == null) return hr;
    if (queue.client != client) adopt(client);
    if (queue.writer == k32.GetCurrentThreadId()) {
        queue.tick(now());
        queue.observeRead(@intCast(padding.?.*));
        burst.observeLevel(@intCast(padding.?.*));
    }
    padding.?.* = burst.report(padding.?.*, queue.buffer) orelse queue.report(padding.?.*);
    return hr;
}

fn hookedRelease(render: *const Render, frames: u32, flags: u32) callconv(.winapi) HRESULT {
    if (!fromCri(@returnAddress())) return original_release.?(render, frames, flags);
    k32.AcquireSRWLockExclusive(&lock);
    defer k32.ReleaseSRWLockExclusive(&lock);
    const hr = original_release.?(render, frames, flags);
    if (hr.failed) return hr;
    const client = queue.client orelse return hr;
    const thread = k32.GetCurrentThreadId();
    if (thread != queue.writer) {
        if (thread == queue.opener or thread == queue.foreign or !threadStartedByCri()) {
            queue.foreign = thread;
            queue.observeOtherWrite(@intCast(frames));
            return hr;
        }
        queue.writer = thread;
        queue.known = false;
        return hr;
    }
    if (!queue.known) return hr;
    var real: u32 = 0;
    if (original_padding.?(client, &real).failed) return hr;
    queue.observeWrite(@intCast(frames), @intCast(real));
    burst.observeLevel(@intCast(real));
    return hr;
}

pub fn start(steps: u32) i32 {
    if (builtin.os.tag != .windows) return ERR_UNSUPPORTED;
    if (steps == 0) return ERR_STEPS;
    if (started.swap(true, .acq_rel)) return ERR_ALREADY;
    steps_per_second = @intCast(steps);
    var frequency: foundation.LARGE_INTEGER = .{ .QuadPart = 0 };
    _ = k32.QueryPerformanceFrequency(&frequency);
    qpc_per_second = frequency.QuadPart;
    const init = ole32.CoInitializeEx(null, com.COINIT_MULTITHREADED);
    defer if (!init.failed) ole32.CoUninitialize();
    var raw: *anyopaque = undefined;
    if (ole32.CoCreateInstance(audio.CLSID_MMDeviceEnumerator, null, com.CLSCTX_ALL, audio.IID_IMMDeviceEnumerator, &raw).failed) return ERR_DEVICE;
    const enumerator: *audio.IMMDeviceEnumerator = @ptrCast(@alignCast(raw));
    defer _ = enumerator.IUnknown.Release();
    var endpoint: ?*audio.IMMDevice = null;
    if (enumerator.GetDefaultAudioEndpoint(.eRender, .eConsole, &endpoint).failed) return ERR_DEVICE;
    const device = endpoint orelse return ERR_DEVICE;
    defer _ = device.IUnknown.Release();
    if (device.Activate(audio.IID_IAudioClient, com.CLSCTX_ALL, null, &raw).failed) return ERR_ACTIVATE;
    const client: *const Client = @ptrCast(@alignCast(raw));
    defer _ = client.IUnknown.Release();
    const table: *Client.VTable = @constCast(client.vtable);
    original_initialize = table.Initialize;
    original_padding = table.GetCurrentPadding;
    original_buffer_size = table.GetBufferSize;
    if (!protect(&table.GetCurrentPadding, &hookedPadding)) return ERR_PROTECT;
    if (burst.prepare(qpc_per_second) and !protect(&table.Initialize, &hookedInitialize)) return ERR_PROTECT;
    return ERR_OK;
}

pub fn chart(playing: bool, out: *State) void {
    var reason = burst.Reason.driving;
    if (playing) {
        k32.AcquireSRWLockExclusive(&lock);
        queue.setChart(true);
        const ready = queue.ready();
        const period = queue.period;
        const rate = queue.rate;
        k32.ReleaseSRWLockExclusive(&lock);
        reason = if (ready) burst.engage(period, rate, steps_per_second) else .queue_not_ready;
    } else {
        reason = burst.currentReason();
        burst.disengage();
    }
    k32.AcquireSRWLockExclusive(&lock);
    defer k32.ReleaseSRWLockExclusive(&lock);
    const q = &queue;
    out.* = .{
        .status = if (q.client == null or q.writer == 0) STATUS_NO_WRITER else if (q.period == 0) STATUS_NO_PERIOD else STATUS_READY,
        .period = @intCast(q.period),
        .period_hr = q.period_hr,
        .queue = @intCast(q.cap),
        .rate = @intCast(q.rate),
        .chart_seconds = q.chart_seconds,
        .excess = excessFrames(q),
        .burst = @intFromEnum(reason),
        .lead_us = burst.leadUs(),
    };
    if (!playing) q.setChart(false);
}

fn excessFrames(q: *const Queue) u32 {
    const cap = if (burst.driving()) burst.targetFrames() else q.cap;
    return if (q.known and q.after > cap) @intCast(q.after - cap) else 0;
}

pub fn excess() u32 {
    k32.AcquireSRWLockExclusive(&lock);
    defer k32.ReleaseSRWLockExclusive(&lock);
    return excessFrames(&queue);
}
