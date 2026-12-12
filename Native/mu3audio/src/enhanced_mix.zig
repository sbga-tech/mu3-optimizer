const std = @import("std");
const w32 = @import("win32");
const pcm = @import("pcm.zig");
const default = @import("enhanced_default.zig");
const exclusive = @import("enhanced_exclusive.zig");

const audio = w32.media.audio;
const endpoints = audio.endpoints;
const com = w32.system.com;
const ole32 = w32.ole32;
const k32 = w32.kernel32;
const foundation = w32.foundation;
const tool_help = w32.system.diagnostics.tool_help;
const HRESULT = w32.zig.HRESULT;
const Guid = w32.zig.Guid;

const Policy = struct {
    const max_programs = 8;
    const ring_ms = 200;
    const capture_buffer_ms = 20;
    const session_poll_ms = 250;
    const activation_timeout_ms = 2000;
    const late_packets = 2;
    const max_ancestors = 16;
    const game_paused_ms = 50;
};

const channels = 2;
const max_rate = 192000;
const ms_per_second = 1000;
const hundred_ns_per_ms = 10_000;
const ring_frames = Policy.ring_ms * max_rate / ms_per_second;
const interpolation_lead = 3;
const float_bits = 32;
const float_block = channels * float_bits / 8;
const decibels_per_decade = 20;
const vt_blob = 65;
const loopback_device = std.unicode.utf8ToUtf16LeStringLiteral("VAD\\Process_Loopback");

pub const State = extern struct {
    programs: u32,
    failed_programs: u32,
    level_frames: u32,
    target_frames: u32,
    between_frames: u32,
    correction_ppm_x100: i32,
    silent_frames: u32,
    discarded_frames: u32,
    cut_frames: u32,
    cuts: u32,
    largest_cut_frames: u32,
    clipped_samples: u32,
    gain_db_x100: i32,
    muted: u32,
};

const SlotState = enum(u8) { free, running, closing, closed };

const Slot = struct {
    state: std.atomic.Value(SlotState) = .init(.free),
    pid: u32 = 0,
    ring: [ring_frames * channels]f32 = undefined,
    written: std.atomic.Value(u64) = .init(0),
    consumed: std.atomic.Value(u64) = .init(0),
    last_packet: std.atomic.Value(i64) = .init(0),
    largest_packet: std.atomic.Value(u32) = .init(0),
    window_packet: std.atomic.Value(u32) = .init(0),
    taken: std.atomic.Value(u64) = .init(0),
    taken_at_wake: u64 = 0,
    last_wake: i64 = 0,
    largest_between: std.atomic.Value(u32) = .init(0),
    window_started: i64 = 0,
    previous_span: u32 = 0,
    current_span: u32 = 0,
    step_bits: std.atomic.Value(u64) = .init(@bitCast(@as(f64, 1))),
    level_sum: std.atomic.Value(u64) = .init(0),
    level_count: std.atomic.Value(u32) = .init(0),
    last_level: std.atomic.Value(u32) = .init(0),
    correction: std.atomic.Value(i32) = .init(0),
    steering: exclusive.Steering = .{},
    consuming: bool = false,
    refilling: bool = true,
    fraction: f64 = 0,
    resumed: std.atomic.Value(bool) = .init(false),
};

const PropValue = extern struct {
    vt: u16,
    reserved: [3]u16 = .{ 0, 0, 0 },
    size: u32,
    pad: u32 = 0,
    data: ?*const anyopaque,
};

const ActivateFn = *const fn ([*:0]const u16, *const Guid, *const PropValue, *Handler, *?*audio.IActivateAudioInterfaceAsyncOperation) callconv(.winapi) HRESULT;

fn Callback(comptime iid: *const Guid, comptime Arg: type, comptime call: fn (Arg) void) type {
    return extern struct {
        vtable: *const VTable = &table,

        const Self = @This();
        const VTable = extern struct {
            query: *const fn (*Self, *const Guid, *?*anyopaque) callconv(.winapi) HRESULT,
            add_ref: *const fn (*Self) callconv(.winapi) u32,
            release: *const fn (*Self) callconv(.winapi) u32,
            invoke: *const fn (*Self, Arg) callconv(.winapi) HRESULT,
        };
        const table: VTable = .{ .query = query, .add_ref = count, .release = count, .invoke = invoke };

        fn query(self: *Self, wanted: *const Guid, out: *?*anyopaque) callconv(.winapi) HRESULT {
            if (same(wanted, com.IID_IUnknown) or same(wanted, com.IID_IAgileObject) or same(wanted, iid)) {
                out.* = self;
                return HRESULT.fromInt(0);
            }
            out.* = null;
            return foundation.E_NOINTERFACE;
        }

        fn count(_: *Self) callconv(.winapi) u32 {
            return 1;
        }

        fn invoke(_: *Self, arg: Arg) callconv(.winapi) HRESULT {
            call(arg);
            return HRESULT.fromInt(0);
        }
    };
}

const Handler = Callback(audio.IID_IActivateAudioInterfaceCompletionHandler, ?*audio.IActivateAudioInterfaceAsyncOperation, activated);
const VolumeListener = Callback(endpoints.IID_IAudioEndpointVolumeCallback, ?*audio.AUDIO_VOLUME_NOTIFICATION_DATA, volumeChanged);
const hardware_volume = 0x1;

var slots: [Policy.max_programs]Slot = undefined;
var slots_ready = false;
var running: std.atomic.Value(bool) = .init(false);
var cable: [default.max_text:0]u16 = undefined;
var game: pcm.Format = .{ .kind = .int16, .channels = 2, .rate = 48000 };
var capture_rate: u32 = 0;
var qpc_per_second: i64 = 0;
var activate_async: ?ActivateFn = null;
var activation_done: ?foundation.HANDLE = null;
var handler: Handler = .{};
var volume_listener: VolumeListener = .{};
var cable_volume: ?*endpoints.IAudioEndpointVolume = null;
var speaker_volume: ?*endpoints.IAudioEndpointVolume = null;
var speaker_listener: VolumeListener = .{};
var gain_bits: std.atomic.Value(u32) = .init(@bitCast(@as(f32, 1)));
var gain_db_x100: std.atomic.Value(i32) = .init(0);
var muted: std.atomic.Value(bool) = .init(false);
var largest_write: std.atomic.Value(u32) = .init(0);
var window_write: std.atomic.Value(u32) = .init(0);
var last_add: i64 = 0;
var silent_frames: std.atomic.Value(u32) = .init(0);
var discarded_frames: std.atomic.Value(u32) = .init(0);
var cut_frames: std.atomic.Value(u32) = .init(0);
var cuts: std.atomic.Value(u32) = .init(0);
var largest_cut: std.atomic.Value(u32) = .init(0);
var last_cut_pid: std.atomic.Value(u32) = .init(0);
var clipped: std.atomic.Value(u32) = .init(0);
var failed_programs: std.atomic.Value(u32) = .init(0);

fn same(a: *const Guid, b: *const Guid) bool {
    return std.mem.eql(u8, std.mem.asBytes(a), std.mem.asBytes(b));
}

fn activated(_: ?*audio.IActivateAudioInterfaceAsyncOperation) void {
    if (activation_done) |e| _ = k32.SetEvent(e);
}

fn volumeChanged(_: ?*audio.AUDIO_VOLUME_NOTIFICATION_DATA) void {
    readGain();
}

fn readLevel(v: *endpoints.IAudioEndpointVolume, db: *f32, mute: *bool) bool {
    var m: i32 = 0;
    if (v.GetMute(&m).failed or v.GetMasterVolumeLevel(db).failed) return false;
    mute.* = m != 0;
    return true;
}

fn readGain() void {
    const v = cable_volume orelse return;
    var db: f32 = 0;
    var mute = false;
    if (!readLevel(v, &db, &mute)) return;
    if (speaker_volume) |s| {
        var speaker_db: f32 = 0;
        var speaker_mute = false;
        if (!readLevel(s, &speaker_db, &speaker_mute)) return;
        db += speaker_db;
        mute = mute or speaker_mute;
    }
    muted.store(mute, .release);
    gain_db_x100.store(@intFromFloat(@round(db * 100)), .release);
    const gain: f32 = if (mute) 0 else std.math.pow(f32, 10, db / decibels_per_decade);
    gain_bits.store(@bitCast(gain), .release);
}

pub fn appliesSpeakerVolume() bool {
    return speaker_volume != null;
}

fn watchSpeakers(device: *audio.IMMDevice) void {
    var raw: *anyopaque = undefined;
    if (device.Activate(endpoints.IID_IAudioEndpointVolume, com.CLSCTX_ALL, null, &raw).failed) return;
    const volume: *endpoints.IAudioEndpointVolume = @ptrCast(@alignCast(raw));
    var support: u32 = 0;
    if (volume.QueryHardwareSupport(&support).failed or support & hardware_volume != 0) {
        _ = volume.IUnknown.Release();
        return;
    }
    speaker_volume = volume;
    _ = volume.RegisterControlChangeNotify(@ptrCast(&speaker_listener));
}

fn now() i64 {
    var t: foundation.LARGE_INTEGER = .{ .QuadPart = 0 };
    _ = k32.QueryPerformanceCounter(&t);
    return t.QuadPart;
}

fn watchVolume(device: *audio.IMMDevice) bool {
    var raw: *anyopaque = undefined;
    if (device.Activate(endpoints.IID_IAudioEndpointVolume, com.CLSCTX_ALL, null, &raw).failed) return false;
    const volume: *endpoints.IAudioEndpointVolume = @ptrCast(@alignCast(raw));
    cable_volume = volume;
    readGain();
    return !volume.RegisterControlChangeNotify(@ptrCast(&volume_listener)).failed;
}

fn cableRate(device: *audio.IMMDevice) ?u32 {
    var raw: *anyopaque = undefined;
    if (device.Activate(audio.IID_IAudioClient, com.CLSCTX_ALL, null, &raw).failed) return null;
    const client: *audio.IAudioClient = @ptrCast(@alignCast(raw));
    defer _ = client.IUnknown.Release();
    var found: ?*audio.WAVEFORMATEX = null;
    if (client.GetMixFormat(&found).failed) return null;
    const f = found orelse return null;
    defer ole32.CoTaskMemFree(f);
    return f.nSamplesPerSec;
}

pub fn start(cable_id: [*:0]const u16, format: pcm.Format, speakers: *audio.IMMDevice) HRESULT {
    game = format;
    largest_write.store(0, .release);
    window_write.store(0, .release);
    last_add = 0;
    for (&slots) |*slot| slot.* = .{};
    slots_ready = true;
    const span = std.mem.span(cable_id);
    @memcpy(cable[0..span.len], span);
    cable[span.len] = 0;
    var frequency: foundation.LARGE_INTEGER = .{ .QuadPart = 0 };
    _ = k32.QueryPerformanceFrequency(&frequency);
    qpc_per_second = frequency.QuadPart;
    findAncestors();
    const module = k32.LoadLibraryW(std.unicode.utf8ToUtf16LeStringLiteral("mmdevapi.dll")) orelse return foundation.E_FAIL;
    activate_async = @ptrCast(k32.GetProcAddress(module, "ActivateAudioInterfaceAsync") orelse return foundation.E_FAIL);
    activation_done = k32.CreateEventW(null, 0, 0, null) orelse return foundation.E_FAIL;
    var raw: *anyopaque = undefined;
    var hr = ole32.CoCreateInstance(audio.CLSID_MMDeviceEnumerator, null, com.CLSCTX_ALL, audio.IID_IMMDeviceEnumerator, &raw);
    if (hr.failed) return hr;
    const enumerator: *audio.IMMDeviceEnumerator = @ptrCast(@alignCast(raw));
    defer _ = enumerator.IUnknown.Release();
    var endpoint: ?*audio.IMMDevice = null;
    hr = enumerator.GetDevice(&cable, &endpoint);
    const device = endpoint orelse return if (hr.failed) hr else foundation.E_FAIL;
    defer _ = device.IUnknown.Release();
    capture_rate = cableRate(device) orelse return foundation.E_FAIL;
    if (capture_rate > max_rate) return audio.AUDCLNT_E_UNSUPPORTED_FORMAT;
    watchSpeakers(speakers);
    if (!watchVolume(device)) return foundation.E_FAIL;
    running.store(true, .release);
    const manager = std.Thread.spawn(.{}, manage, .{}) catch {
        running.store(false, .release);
        return foundation.E_FAIL;
    };
    manager.detach();
    const steering = std.Thread.spawn(.{}, steer, .{}) catch return HRESULT.fromInt(0);
    steering.detach();
    return HRESULT.fromInt(0);
}

pub fn stop() void {
    running.store(false, .release);
    if (!slots_ready) return;
    for (&slots) |*slot| {
        if (slot.state.load(.acquire) == .running) slot.state.store(.closing, .release);
    }
}

fn manage() void {
    const init = ole32.CoInitializeEx(null, com.COINIT_MULTITHREADED);
    defer if (!init.failed) ole32.CoUninitialize();
    var raw: *anyopaque = undefined;
    if (ole32.CoCreateInstance(audio.CLSID_MMDeviceEnumerator, null, com.CLSCTX_ALL, audio.IID_IMMDeviceEnumerator, &raw).failed) return;
    const enumerator: *audio.IMMDeviceEnumerator = @ptrCast(@alignCast(raw));
    defer _ = enumerator.IUnknown.Release();
    while (running.load(.acquire)) {
        var pids: [Policy.max_programs * 2]u32 = undefined;
        const n = default.othersOn(enumerator, &cable, false, &pids);
        const present = pids[0..n];
        for (&slots) |*slot| {
            if (slot.state.load(.acquire) == .running and std.mem.indexOfScalar(u32, present, slot.pid) == null) slot.state.store(.closing, .release);
        }
        for (present) |pid| {
            if (captured(pid) or std.mem.indexOfScalar(u32, ancestors[0..ancestor_count], pid) != null) continue;
            const slot = freeSlot() orelse break;
            if (!open(slot, pid)) _ = failed_programs.fetchAdd(1, .monotonic);
        }
        k32.Sleep(Policy.session_poll_ms);
    }
}

var ancestors: [Policy.max_ancestors]u32 = undefined;
var ancestor_count: usize = 0;

fn parentOf(snapshot: foundation.HANDLE, pid: u32) ?u32 {
    var entry = std.mem.zeroes(tool_help.PROCESSENTRY32W);
    entry.dwSize = @sizeOf(tool_help.PROCESSENTRY32W);
    var more = k32.Process32FirstW(snapshot, &entry) != 0;
    while (more) : (more = k32.Process32NextW(snapshot, &entry) != 0) {
        if (entry.th32ProcessID == pid) return entry.th32ParentProcessID;
    }
    return null;
}

fn findAncestors() void {
    ancestor_count = 0;
    const snapshot = k32.CreateToolhelp32Snapshot(tool_help.TH32CS_SNAPPROCESS, 0);
    if (snapshot == foundation.INVALID_HANDLE_VALUE) return;
    defer _ = k32.CloseHandle(snapshot);
    var pid = k32.GetCurrentProcessId();
    while (ancestor_count < ancestors.len) {
        const parent = parentOf(snapshot, pid) orelse return;
        if (parent == 0 or std.mem.indexOfScalar(u32, ancestors[0..ancestor_count], parent) != null) return;
        ancestors[ancestor_count] = parent;
        ancestor_count += 1;
        pid = parent;
    }
}

fn captured(pid: u32) bool {
    for (&slots) |*slot| {
        const s = slot.state.load(.acquire);
        if ((s == .running or s == .closing) and slot.pid == pid) return true;
    }
    return false;
}

fn freeSlot() ?*Slot {
    for (&slots) |*slot| {
        if (slot.state.load(.acquire) == .free) return slot;
    }
    return null;
}

fn activate(pid: u32) ?*audio.IAudioClient {
    const params = audio.AUDIOCLIENT_ACTIVATION_PARAMS{
        .ActivationType = .PROCESS_LOOPBACK,
        .Anonymous = .{ .ProcessLoopbackParams = .{ .TargetProcessId = pid, .ProcessLoopbackMode = .INCLUDE_TARGET_PROCESS_TREE } },
    };
    const blob: PropValue = .{ .vt = vt_blob, .size = @sizeOf(@TypeOf(params)), .data = &params };
    var operation: ?*audio.IActivateAudioInterfaceAsyncOperation = null;
    if (activate_async.?(loopback_device, audio.IID_IAudioClient, &blob, &handler, &operation).failed) return null;
    const op = operation orelse return null;
    defer _ = op.IUnknown.Release();
    if (k32.WaitForSingleObject(activation_done, Policy.activation_timeout_ms) != foundation.WAIT_OBJECT_0) return null;
    var result = HRESULT.fromInt(0);
    var unknown: ?*com.IUnknown = null;
    if (op.GetActivateResult(&result, &unknown).failed or result.failed) return null;
    const object = unknown orelse return null;
    defer _ = object.Release();
    var raw: *anyopaque = undefined;
    if (object.QueryInterface(audio.IID_IAudioClient, &raw).failed) return null;
    return @ptrCast(@alignCast(raw));
}

fn open(slot: *Slot, pid: u32) bool {
    const client = activate(pid) orelse return false;
    const wave: audio.WAVEFORMATEX = .{
        .wFormatTag = @intCast(w32.media.multimedia.WAVE_FORMAT_IEEE_FLOAT),
        .nChannels = channels,
        .nSamplesPerSec = capture_rate,
        .nAvgBytesPerSec = capture_rate * float_block,
        .nBlockAlign = float_block,
        .wBitsPerSample = float_bits,
        .cbSize = 0,
    };
    const flags = audio.AUDCLNT_STREAMFLAGS_LOOPBACK | audio.AUDCLNT_STREAMFLAGS_EVENTCALLBACK | audio.AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM;
    var ok = false;
    defer if (!ok) {
        _ = client.IUnknown.Release();
    };
    if (client.Initialize(.SHARED, flags, Policy.capture_buffer_ms * hundred_ns_per_ms, 0, &wave, null).failed) return false;
    const wake = k32.CreateEventW(null, 0, 0, null) orelse return false;
    if (client.SetEventHandle(wake).failed) return false;
    var raw: *anyopaque = undefined;
    if (client.GetService(audio.IID_IAudioCaptureClient, &raw).failed) return false;
    const capture: *audio.IAudioCaptureClient = @ptrCast(@alignCast(raw));
    slot.* = .{ .pid = pid };
    slot.step_bits.store(@bitCast(@as(f64, @floatFromInt(capture_rate)) / @as(f64, @floatFromInt(game.rate))), .release);
    if (client.Start().failed) return false;
    slot.state.store(.running, .release);
    const thread = std.Thread.spawn(.{}, run, .{ slot, client, capture, wake }) catch {
        _ = client.Stop();
        slot.state.store(.free, .release);
        return false;
    };
    thread.detach();
    ok = true;
    return true;
}

fn run(slot: *Slot, client: *audio.IAudioClient, capture: *audio.IAudioCaptureClient, wake: foundation.HANDLE) void {
    _ = k32.SetThreadPriority(k32.GetCurrentThread(), w32.system.threading.THREAD_PRIORITY_TIME_CRITICAL);
    while (slot.state.load(.acquire) == .running) {
        _ = k32.WaitForSingleObject(wake, Policy.session_poll_ms);
        if (!drain(slot, capture)) break;
    }
    _ = client.Stop();
    _ = capture.IUnknown.Release();
    _ = client.IUnknown.Release();
    _ = k32.CloseHandle(wake);
    slot.state.store(.closed, .release);
}

fn drain(slot: *Slot, capture: *audio.IAudioCaptureClient) bool {
    var arrived = false;
    defer if (arrived) noteWake(slot);
    while (true) {
        var next: u32 = 0;
        if (capture.GetNextPacketSize(&next).failed) return false;
        if (next == 0) return true;
        var data: ?*u8 = null;
        var frames: u32 = 0;
        var flags: u32 = 0;
        if (capture.GetBuffer(&data, &frames, &flags, null, null).failed) return false;
        const silent = flags & @as(u32, @intCast(@intFromEnum(audio.AUDCLNT_BUFFERFLAGS_SILENT))) != 0;
        push(slot, if (silent or data == null) null else @ptrCast(@alignCast(data.?)), frames);
        if (capture.ReleaseBuffer(frames).failed) return false;
        if (frames == 0) continue;
        arrived = true;
        _ = slot.window_packet.fetchMax(frames, .monotonic);
        if (slot.largest_packet.load(.acquire) == 0) slot.largest_packet.store(frames, .release);
        slot.last_packet.store(now(), .release);
    }
}

fn noteWake(slot: *Slot) void {
    const t = now();
    const taken = slot.taken.load(.acquire);
    const window_ticks = qpc_per_second * @as(i64, @intFromFloat(exclusive.settle_seconds));
    const elapsed = t - slot.window_started;
    if (elapsed >= window_ticks) {
        slot.previous_span = if (elapsed < 2 * window_ticks) slot.current_span else 0;
        slot.current_span = 0;
        slot.window_started = t;
    }
    if (slot.last_wake != 0 and t - slot.last_wake < lateAfter(slot)) {
        slot.current_span = @max(slot.current_span, @as(u32, @intCast(taken - slot.taken_at_wake)));
    } else {
        slot.resumed.store(true, .release);
    }
    slot.largest_between.store(@max(slot.current_span, slot.previous_span), .release);
    slot.last_wake = t;
    slot.taken_at_wake = taken;
}

fn startAtGoal(slot: *Slot, goal: u32) void {
    const end = slot.written.load(.acquire);
    const from = slot.consumed.load(.monotonic);
    if (end - from <= goal) return;
    _ = discarded_frames.fetchAdd(@intCast(end - goal - from), .monotonic);
    slot.consumed.store(end - goal, .release);
}

pub fn lastCutPid() u32 {
    return last_cut_pid.load(.acquire);
}

fn betweenOf(slot: *const Slot) u32 {
    return @max(slot.largest_between.load(.acquire), slot.largest_packet.load(.acquire));
}

fn steerableFrames() u64 {
    return @intFromFloat(exclusive.Steering.limit * @as(f64, @floatFromInt(capture_rate)) * exclusive.settle_seconds);
}

fn push(slot: *Slot, data: ?[*]const f32, frames: u32) void {
    const w = slot.written.load(.monotonic);
    if (frames > ring_frames - (w - slot.consumed.load(.acquire))) return;
    const offset: usize = @intCast(w % ring_frames);
    const first = @min(frames, ring_frames - offset) * channels;
    const tail = slot.ring[offset * channels ..][0..first];
    const head = slot.ring[0 .. frames * channels - first];
    if (data) |d| {
        @memcpy(tail, d[0..first]);
        @memcpy(head, d[first..][0..head.len]);
    } else {
        @memset(tail, 0);
        @memset(head, 0);
    }
    slot.written.store(w + frames, .release);
}

fn target(slot: *const Slot) u32 {
    const packet = slot.largest_packet.load(.acquire);
    const write = largest_write.load(.acquire);
    if (packet == 0 or write == 0) return 0;
    const write_at_capture: u32 = @intCast(@as(u64, write) * capture_rate / game.rate);
    return betweenOf(slot) + write_at_capture;
}

fn frameAt(slot: *const Slot, index: u64, c: usize) f32 {
    return slot.ring[@as(usize, @intCast(index % ring_frames)) * channels + c];
}

fn lateAfter(slot: *const Slot) i64 {
    const packet = slot.largest_packet.load(.acquire);
    return @divTrunc(qpc_per_second * @as(i64, packet) * Policy.late_packets, capture_rate);
}

fn othersPlaying(slot: *const Slot) bool {
    return now() - slot.last_packet.load(.acquire) < lateAfter(slot);
}

fn mixSlot(slot: *Slot, sum: []f32, frames: u32) bool {
    const goal = target(slot);
    if (goal == 0) {
        startAtGoal(slot, 0);
        slot.consuming = false;
        return false;
    }
    if (!slot.consuming) {
        slot.consuming = true;
        slot.refilling = true;
        startAtGoal(slot, goal);
    }
    if (slot.resumed.swap(false, .acq_rel)) startAtGoal(slot, goal);
    var from = slot.consumed.load(.monotonic);
    const end = slot.written.load(.acquire);
    if (slot.refilling) {
        if (end - from < goal + interpolation_lead) return false;
        slot.refilling = false;
        slot.fraction = 0;
    }
    if (end - from > @as(u64, goal) + steerableFrames()) {
        const cut: u32 = @intCast(end - goal - from);
        _ = cut_frames.fetchAdd(cut, .monotonic);
        _ = cuts.fetchAdd(1, .monotonic);
        _ = largest_cut.fetchMax(cut, .monotonic);
        last_cut_pid.store(slot.pid, .release);
        from = end - goal;
    }
    const available = end - from;
    _ = slot.level_sum.fetchAdd(available, .monotonic);
    _ = slot.level_count.fetchAdd(1, .monotonic);
    const step: f64 = @bitCast(slot.step_bits.load(.acquire));
    var offset: u64 = 0;
    var frame: u32 = 0;
    while (frame < frames) : (frame += 1) {
        if (offset + interpolation_lead >= available) {
            if (othersPlaying(slot)) _ = silent_frames.fetchAdd(frames - frame, .monotonic);
            slot.refilling = true;
            break;
        }
        const t: f32 = @floatCast(slot.fraction);
        const at = from + offset;
        for (0..channels) |c| {
            sum[@as(usize, frame) * channels + c] += pcm.hermite(frameAt(slot, at, c), frameAt(slot, at + 1, c), frameAt(slot, at + 2, c), frameAt(slot, at + 3, c), t);
        }
        slot.fraction += step;
        const whole = @floor(slot.fraction);
        slot.fraction -= whole;
        offset += @intFromFloat(whole);
    }
    slot.consumed.store(from + offset, .release);
    _ = slot.taken.fetchAdd(offset, .release);
    return true;
}

const max_write = 8192;
var sum_buffer: [max_write * channels]f32 = undefined;

pub fn add(data: ?[*]u8, frames: u32, format: pcm.Format, silent: bool) bool {
    if (!running.load(.acquire)) return false;
    const bytes = data orelse return false;
    if (frames > max_write) return false;
    _ = window_write.fetchMax(frames, .monotonic);
    const t = now();
    if (last_add != 0 and t - last_add > @divTrunc(qpc_per_second * Policy.game_paused_ms, ms_per_second)) {
        for (&slots) |*slot| slot.resumed.store(true, .release);
    }
    last_add = t;
    const sum = sum_buffer[0 .. @as(usize, frames) * channels];
    @memset(sum, 0);
    var mixed = false;
    for (&slots) |*slot| {
        switch (slot.state.load(.acquire)) {
            .running => mixed = mixSlot(slot, sum, frames) or mixed,
            .closed => slot.state.store(.free, .release),
            else => {},
        }
    }
    const gain: f32 = @bitCast(gain_bits.load(.acquire));
    if (!mixed and (silent or gain == 1)) return false;
    var clips: u32 = 0;
    const unchanged_surround = gain == 1 and !silent and (format.kind == .int24in32 or format.kind == .int16 or format.kind == .int24packed);
    const mix_channels = if (unchanged_surround) @min(channels, format.channels) else format.channels;
    for (0..frames) |frame| {
        const base = frame * format.channels;
        for (0..mix_channels) |c| {
            const game_sample = if (silent) 0 else pcm.read(format.kind, bytes, base + c);
            const other = if (c < channels) sum[frame * channels + c] else 0;
            if (pcm.write(format.kind, bytes, base + c, (game_sample + other) * gain)) clips += 1;
        }
    }
    if (clips > 0) _ = clipped.fetchAdd(clips, .monotonic);
    return true;
}

fn steer() void {
    while (running.load(.acquire)) {
        k32.Sleep(exclusive.steering_interval_ms);
        largest_write.store(window_write.swap(0, .acq_rel), .release);
        const base = @as(f64, @floatFromInt(capture_rate)) / @as(f64, @floatFromInt(game.rate));
        for (&slots) |*slot| {
            if (slot.state.load(.acquire) != .running) continue;
            const packet = slot.window_packet.swap(0, .acq_rel);
            if (packet != 0) slot.largest_packet.store(packet, .release);
            const count = slot.level_count.swap(0, .acq_rel);
            const sum = slot.level_sum.swap(0, .acq_rel);
            const goal = target(slot);
            if (count == 0 or goal == 0) continue;
            const level: f64 = @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(count));
            slot.last_level.store(@intFromFloat(level), .release);
            const result = slot.steering.correct(level - @as(f64, @floatFromInt(goal)), @floatFromInt(capture_rate));
            slot.step_bits.store(@bitCast(base * (1 + result.ratio)), .release);
            slot.correction.store(exclusive.ppmHundredths(result.ratio), .release);
        }
    }
}

pub fn state(out: *State) void {
    out.* = std.mem.zeroes(State);
    if (!slots_ready) return;
    var programs: u32 = 0;
    var level: u32 = 0;
    var goal: u32 = 0;
    var between: u32 = 0;
    var correction: i32 = 0;
    for (&slots) |*slot| {
        if (slot.state.load(.acquire) != .running) continue;
        programs += 1;
        level = @max(level, slot.last_level.load(.acquire));
        goal = @max(goal, target(slot));
        between = @max(between, betweenOf(slot));
        if (@abs(slot.correction.load(.acquire)) > @abs(correction)) correction = slot.correction.load(.acquire);
    }
    out.* = .{
        .programs = programs,
        .failed_programs = failed_programs.load(.acquire),
        .level_frames = level,
        .target_frames = goal,
        .between_frames = between,
        .correction_ppm_x100 = correction,
        .silent_frames = silent_frames.load(.acquire),
        .discarded_frames = discarded_frames.load(.acquire),
        .cut_frames = cut_frames.load(.acquire),
        .cuts = cuts.load(.acquire),
        .largest_cut_frames = largest_cut.load(.acquire),
        .clipped_samples = clipped.load(.acquire),
        .gain_db_x100 = gain_db_x100.load(.acquire),
        .muted = @intFromBool(muted.load(.acquire)),
    };
}
