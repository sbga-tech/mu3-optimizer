const std = @import("std");
const builtin = @import("builtin");
const w32 = @import("win32");

const audio = w32.media.audio;
const com = w32.system.com;
const ole32 = w32.ole32;
const k32 = w32.kernel32;
const foundation = w32.foundation;
const HRESULT = w32.zig.HRESULT;
const HANDLE = foundation.HANDLE;

const AUDIO_PERIOD: i32 = 0x00070000;
pub const ERR_OK: i32 = 0;
pub const ERR_UNSUPPORTED: i32 = AUDIO_PERIOD | 1;
pub const ERR_ALREADY: i32 = AUDIO_PERIOD | 2;
pub const ERR_COM: i32 = AUDIO_PERIOD | 3;
pub const ERR_DEVICE: i32 = AUDIO_PERIOD | 4;
pub const ERR_WINDOWS_10: i32 = AUDIO_PERIOD | 5;
pub const ERR_ACTIVATE: i32 = AUDIO_PERIOD | 6;
pub const ERR_FORMAT: i32 = AUDIO_PERIOD | 7;
pub const ERR_QUERY: i32 = AUDIO_PERIOD | 8;
pub const ERR_AT_MINIMUM: i32 = AUDIO_PERIOD | 9;
pub const ERR_NO_SHORTER: i32 = AUDIO_PERIOD | 10;
pub const ERR_STREAM: i32 = AUDIO_PERIOD | 11;
pub const ERR_START: i32 = AUDIO_PERIOD | 12;
pub const ERR_THREAD: i32 = AUDIO_PERIOD | 13;

pub const Periods = extern struct {
    minimum: u32,
    default: u32,
    current: u32,
    rate: u32,
};

const Holder = struct {
    periods: Periods = std.mem.zeroes(Periods),
    status: i32 = ERR_THREAD,
    detail: i32 = 0,
    opened: HANDLE,
    stop: HANDLE,
    thread: ?std.Thread = null,
};

var started: std.atomic.Value(bool) = .init(false);
var holder: ?Holder = null;
var detail: i32 = 0;

fn same(a: HRESULT, b: HRESULT) bool {
    return @as(u32, @bitCast(a)) == @as(u32, @bitCast(b));
}

fn currentPeriod(stream: *audio.IAudioClient3, frames: *u32) HRESULT {
    var format: ?*audio.WAVEFORMATEX = null;
    const hr = stream.GetCurrentSharedModeEnginePeriod(&format, frames);
    if (format) |f| ole32.CoTaskMemFree(f);
    return hr;
}

const Opened = struct { status: i32, hr: HRESULT = HRESULT.fromInt(0), stream: ?*audio.IAudioClient3 = null };

fn failed(status: i32, hr: HRESULT) Opened {
    return .{ .status = status, .hr = hr };
}

fn open(periods: *Periods) Opened {
    var raw: *anyopaque = undefined;
    var hr = ole32.CoCreateInstance(audio.CLSID_MMDeviceEnumerator, null, com.CLSCTX_ALL, audio.IID_IMMDeviceEnumerator, &raw);
    if (hr.failed) return failed(ERR_DEVICE, hr);
    const enumerator: *audio.IMMDeviceEnumerator = @ptrCast(@alignCast(raw));
    defer _ = enumerator.IUnknown.Release();

    var endpoint: ?*audio.IMMDevice = null;
    hr = enumerator.GetDefaultAudioEndpoint(.eRender, .eConsole, &endpoint);
    if (hr.failed) return failed(ERR_DEVICE, hr);
    const device = endpoint orelse return failed(ERR_DEVICE, hr);
    defer _ = device.IUnknown.Release();

    hr = device.Activate(audio.IID_IAudioClient3, com.CLSCTX_ALL, null, &raw);
    if (hr.failed) return failed(if (same(hr, foundation.E_NOINTERFACE)) ERR_WINDOWS_10 else ERR_ACTIVATE, hr);
    const stream: *audio.IAudioClient3 = @ptrCast(@alignCast(raw));
    var keep = false;
    defer if (!keep) {
        _ = stream.IUnknown.Release();
    };

    var mix: ?*audio.WAVEFORMATEX = null;
    hr = stream.IAudioClient.GetMixFormat(&mix);
    if (hr.failed) return failed(ERR_FORMAT, hr);
    const format = mix orelse return failed(ERR_FORMAT, hr);
    defer ole32.CoTaskMemFree(format);
    periods.rate = format.nSamplesPerSec;

    var fundamental: u32 = 0;
    var maximum: u32 = 0;
    hr = stream.GetSharedModeEnginePeriod(format, &periods.default, &fundamental, &periods.minimum, &maximum);
    if (hr.failed) return failed(ERR_QUERY, hr);
    hr = currentPeriod(stream, &periods.current);
    if (hr.failed) return failed(ERR_QUERY, hr);
    if (periods.minimum >= periods.default) return failed(ERR_NO_SHORTER, hr);
    if (periods.current <= periods.minimum) return failed(ERR_AT_MINIMUM, hr);

    hr = stream.InitializeSharedAudioStream(0, periods.minimum, format, null);
    if (hr.failed) return failed(ERR_STREAM, hr);
    hr = stream.IAudioClient.Start();
    if (hr.failed) return failed(ERR_START, hr);
    hr = currentPeriod(stream, &periods.current);
    if (hr.failed) {
        _ = stream.IAudioClient.Stop();
        return failed(ERR_QUERY, hr);
    }

    keep = true;
    return .{ .status = ERR_OK, .stream = stream };
}

fn hold(h: *Holder) void {
    const init = ole32.CoInitializeEx(null, com.COINIT_MULTITHREADED);
    if (init.failed) {
        h.status = ERR_COM;
        h.detail = @bitCast(init);
        _ = k32.SetEvent(h.opened);
        return;
    }
    defer ole32.CoUninitialize();
    const result = open(&h.periods);
    h.status = result.status;
    h.detail = @bitCast(result.hr);
    _ = k32.SetEvent(h.opened);
    const stream = result.stream orelse return;
    _ = k32.WaitForSingleObject(h.stop, std.math.maxInt(u32));
    _ = stream.IAudioClient.Stop();
    _ = stream.IUnknown.Release();
}

pub fn start(periods: *Periods) i32 {
    periods.* = std.mem.zeroes(Periods);
    if (builtin.os.tag != .windows) return ERR_UNSUPPORTED;
    if (started.swap(true, .acq_rel)) return ERR_ALREADY;
    const opened = k32.CreateEventW(null, 1, 0, null) orelse return ERR_THREAD;
    const stop = k32.CreateEventW(null, 1, 0, null) orelse return ERR_THREAD;
    holder = .{ .opened = opened, .stop = stop };
    const h = &holder.?;
    h.thread = std.Thread.spawn(.{}, hold, .{h}) catch return ERR_THREAD;
    _ = k32.WaitForSingleObject(opened, std.math.maxInt(u32));
    periods.* = h.periods;
    detail = h.detail;
    if (h.status != ERR_OK) {
        h.thread.?.join();
        h.thread = null;
    }
    return h.status;
}

pub fn release() void {
    const h = if (holder) |*h| h else return;
    const thread = h.thread orelse return;
    _ = k32.SetEvent(h.stop);
    thread.join();
    h.thread = null;
}

var stood_down = false;

pub fn standDown() void {
    const h = if (holder) |*h| h else return;
    if (h.thread == null) return;
    release();
    stood_down = true;
}

pub fn resumeAfterStandDown() void {
    if (!stood_down) return;
    stood_down = false;
    const h = &holder.?;
    _ = k32.ResetEvent(h.stop);
    _ = k32.ResetEvent(h.opened);
    h.thread = std.Thread.spawn(.{}, hold, .{h}) catch return;
    _ = k32.WaitForSingleObject(h.opened, std.math.maxInt(u32));
    if (h.status != ERR_OK) {
        h.thread.?.join();
        h.thread = null;
    }
}

pub fn lastDetail() i32 {
    return detail;
}
