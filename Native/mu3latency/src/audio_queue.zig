const std = @import("std");
const builtin = @import("builtin");
const w32 = @import("win32");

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

pub const PHASE_WAITING: u32 = 0;
pub const PHASE_LEARNING: u32 = 1;
pub const PHASE_ACTIVE: u32 = 2;

const Policy = struct {
    const spare_ms = 1;
    const memory_seconds = 30;
    const measuring_seconds = 10;
    const writer_quiet_ms = 100;
    const queue_step_frames = 16;
    const period_votes_needed = 16;
    const period_votes_kept = 32;
};

const ms_per_second = 1000;
const settle_seconds = Policy.measuring_seconds + Policy.memory_seconds;
const fallback_rate = 48000;

const pe = struct {
    const new_header_field = 0x3C;
    const signature_size = 4;
    const file_header_size = 20;
    const optional_size_of_image_field = 56;
    const size_of_image_field = signature_size + file_header_size + optional_size_of_image_field;
};

pub const State = extern struct {
    phase: u32,
    period: u32,
    queue: u32,
    rate: u32,
    settle_seconds: u32,
};

const Client = audio.IAudioClient;
const Render = audio.IAudioRenderClient;
const PaddingFn = @FieldType(Client.VTable, "GetCurrentPadding");
const BufferSizeFn = @FieldType(Client.VTable, "GetBufferSize");
const ReleaseFn = @FieldType(Render.VTable, "ReleaseBuffer");

var started: std.atomic.Value(bool) = .init(false);
var original_padding: ?PaddingFn = null;
var original_buffer_size: ?BufferSizeFn = null;
var original_release: ?ReleaseFn = null;
var cri_base: usize = 0;
var cri_end: usize = 0;
var qpc_per_second: i64 = 0;

var lock: w32.system.threading.RTL_SRWLOCK = .{ .Ptr = null };
var queue: Queue = .{};

/// Engine pulls are inferred from drops in the real padding between CRI's own reads and writes.
/// A drop that is not a whole number of engine periods is a short pull: the engine got less than a period.
const Queue = struct {
    client: ?*const Client = null,
    thread: u32 = 0,
    thread_write: i64 = 0,
    buffer: i32 = 0,
    rate: i32 = fallback_rate,
    known: bool = false,
    after: i32 = 0,
    read: i32 = 0,
    candidate: i32 = 0,
    votes: i32 = 0,
    period: i32 = 0,
    cap: i32 = 0,
    filled: bool = false,
    second: i64 = 0,
    seconds_seen: u32 = 0,
    worst: [Policy.memory_seconds]i32 = @splat(std.math.minInt(i32)),

    fn reset(q: *Queue, client: *const Client, buffer: i32, rate: i32) void {
        q.* = .{ .client = client, .thread = q.thread, .buffer = buffer, .rate = rate, .cap = buffer };
    }

    fn framesIn(q: *const Queue, ms: i32) i32 {
        return @divTrunc(q.rate * ms, ms_per_second);
    }

    fn margin(q: *const Queue) i32 {
        return q.framesIn(Policy.spare_ms);
    }

    fn tick(q: *Queue, at: i64) void {
        const second = @divTrunc(at, qpc_per_second);
        if (q.second == 0) q.second = second;
        while (q.second < second) {
            q.second += 1;
            if (q.period != 0) q.seconds_seen += 1;
            q.worst[@intCast(@mod(q.second, Policy.memory_seconds))] = std.math.minInt(i32);
            q.steer();
        }
    }

    fn vote(q: *Queue, drop: i32) void {
        if (drop == q.candidate) {
            q.votes = @min(q.votes + 1, Policy.period_votes_kept);
        } else {
            q.votes -= 1;
            if (q.votes <= 0) {
                q.candidate = drop;
                q.votes = 1;
            }
        }
        if (q.votes >= Policy.period_votes_needed and q.candidate != q.period) {
            q.period = q.candidate;
            q.worst = @splat(std.math.minInt(i32));
            q.seconds_seen = 0;
            q.cap = q.buffer;
        }
    }

    /// `drop` frames left the buffer since the last known level; `clean_spare` is what the last pull left if none came short.
    /// Shortfalls count towards the queue only once the buffer has reached the current queue length, so filling up after a raise is not mistaken for one.
    fn pulled(q: *Queue, drop: i32, clean_spare: i32) void {
        q.vote(drop);
        if (q.period == 0) return;
        const rest = @mod(drop, q.period);
        const spare = if (rest == 0) clean_spare else rest - q.period;
        if (!q.filled and spare >= 0) return;
        const slot = &q.worst[@intCast(@mod(q.second, Policy.memory_seconds))];
        slot.* = @max(slot.*, q.cap - q.period - spare);
        if (spare < q.margin()) q.steer();
    }

    fn steer(q: *Queue) void {
        if (q.period == 0 or q.seconds_seen < Policy.measuring_seconds) return;
        var worst: i32 = 0;
        for (q.worst) |w| worst = @max(worst, w);
        const wanted = q.period + worst + q.margin();
        const rounded = @divTrunc(wanted + Policy.queue_step_frames - 1, Policy.queue_step_frames) * Policy.queue_step_frames;
        const cap = std.math.clamp(rounded, q.period + q.margin(), q.buffer);
        if (cap > q.cap) q.filled = false;
        q.cap = cap;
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

fn protect(slot: anytype, value: @TypeOf(slot.*)) bool {
    var old: memory.PAGE_PROTECTION_FLAGS = undefined;
    if (k32.VirtualProtect(@ptrCast(slot), @sizeOf(@TypeOf(slot.*)), memory.PAGE_READWRITE, &old) == 0) return false;
    slot.* = value;
    _ = k32.VirtualProtect(@ptrCast(slot), @sizeOf(@TypeOf(slot.*)), old, &old);
    return true;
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
    queue.reset(client, @intCast(buffer), rate);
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

fn hookedPadding(client: *const Client, padding: ?*u32) callconv(.winapi) HRESULT {
    if (!fromCri(@returnAddress())) return original_padding.?(client, padding);
    k32.AcquireSRWLockExclusive(&lock);
    defer k32.ReleaseSRWLockExclusive(&lock);
    const hr = original_padding.?(client, padding);
    if (hr.failed or padding == null) return hr;
    if (queue.client != client) adopt(client);
    if (queue.thread == k32.GetCurrentThreadId()) {
        queue.tick(now());
        queue.observeRead(@intCast(padding.?.*));
    }
    padding.?.* = queue.report(padding.?.*);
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
    const at = now();
    if (queue.thread != thread) {
        if (queue.thread != 0 and at - queue.thread_write < @divTrunc(qpc_per_second * Policy.writer_quiet_ms, ms_per_second)) {
            queue.observeOtherWrite(@intCast(frames));
            return hr;
        }
        queue.thread = thread;
        queue.thread_write = at;
        queue.known = false;
        return hr;
    }
    queue.thread_write = at;
    if (!queue.known) return hr;
    var real: u32 = 0;
    if (original_padding.?(client, &real).failed) return hr;
    queue.observeWrite(@intCast(frames), @intCast(real));
    return hr;
}

pub fn start() i32 {
    if (builtin.os.tag != .windows) return ERR_UNSUPPORTED;
    if (started.swap(true, .acq_rel)) return ERR_ALREADY;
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
    original_padding = table.GetCurrentPadding;
    original_buffer_size = table.GetBufferSize;
    if (!protect(&table.GetCurrentPadding, &hookedPadding)) return ERR_PROTECT;
    return ERR_OK;
}

pub fn state(out: *State) void {
    k32.AcquireSRWLockExclusive(&lock);
    defer k32.ReleaseSRWLockExclusive(&lock);
    const q = &queue;
    out.* = .{
        .phase = if (q.client == null or q.thread == 0) PHASE_WAITING else if (q.cap >= q.buffer) PHASE_LEARNING else PHASE_ACTIVE,
        .period = @intCast(q.period),
        .queue = @intCast(q.cap),
        .rate = @intCast(q.rate),
        .settle_seconds = settle_seconds,
    };
}
