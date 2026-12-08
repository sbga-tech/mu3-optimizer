const std = @import("std");
const w32 = @import("win32");
const pcm = @import("pcm.zig");

const audio = w32.media.audio;
const HRESULT = w32.zig.HRESULT;

const substitutes = [_]pcm.Kind{ .int32, .int24packed, .float32, .int24in32, .int16 };
const opens_with_preemption = 2;

pub const Choice = struct {
    cri: pcm.Format,
    device: pcm.Format,
    mask: u32,

    pub fn substituted(self: Choice) bool {
        return self.cri.kind != self.device.kind;
    }
};

var active: ?Choice = null;
var shadow: []u8 = &.{};
var real: ?[*]u8 = null;

pub fn parse(format: ?*const audio.WAVEFORMATEX) ?struct { format: pcm.Format, mask: u32 } {
    const f = format orelse return null;
    const parsed = pcm.ofMix(f) orelse return null;
    const extensible = f.wFormatTag == w32.media.kernel_streaming.WAVE_FORMAT_EXTENSIBLE;
    const mask = if (extensible) @as(*const audio.WAVEFORMATEXTENSIBLE, @ptrCast(f)).dwChannelMask else pcm.defaultMask(parsed.channels);
    return .{ .format = parsed, .mask = mask };
}

pub const Trial = struct {
    flags: u32,
    duration: i64,
    periodicity: i64,
};

pub const Refused = struct {
    kinds: u32 = 0,
    hr: HRESULT = HRESULT.fromInt(0),
    unlisted_kinds: u32 = 0,
    unlisted_hr: HRESULT = HRESULT.fromInt(0),
};

fn bit(kind: pcm.Kind) u32 {
    return @as(u32, 1) << @intCast(@intFromEnum(kind));
}

fn activate(device: *audio.IMMDevice) ?*audio.IAudioClient {
    var raw: *anyopaque = undefined;
    if (device.Activate(audio.IID_IAudioClient, w32.system.com.CLSCTX_ALL, null, &raw).failed) return null;
    return @ptrCast(@alignCast(raw));
}

fn supported(client: *audio.IAudioClient, f: pcm.Format, mask: u32) HRESULT {
    const wave = pcm.waveWithMask(f, mask);
    return client.IsFormatSupported(.EXCLUSIVE, @ptrCast(&wave), null);
}

fn lists(client: *audio.IAudioClient, f: pcm.Format, mask: u32) bool {
    return @as(i32, @bitCast(supported(client, f, mask))) == 0;
}

pub fn listed(device: *audio.IMMDevice, cri: pcm.Format, mask: u32) bool {
    const client = activate(device) orelse return false;
    defer _ = client.IUnknown.Release();
    if (lists(client, cri, mask)) return true;
    for (substitutes) |kind| {
        if (lists(client, .{ .kind = kind, .channels = cri.channels, .rate = cri.rate }, mask)) return true;
    }
    return false;
}

fn opens(device: *audio.IMMDevice, f: pcm.Format, mask: u32, trial: Trial, refused: *Refused) bool {
    const wave = pcm.waveWithMask(f, mask);
    var hr = HRESULT.fromInt(0);
    for (0..opens_with_preemption) |_| {
        const client = activate(device) orelse return false;
        defer _ = client.IUnknown.Release();
        const listing = supported(client, f, mask);
        if (@as(i32, @bitCast(listing)) != 0) {
            refused.unlisted_kinds |= bit(f.kind);
            refused.unlisted_hr = listing;
            return false;
        }
        hr = client.Initialize(.EXCLUSIVE, trial.flags, trial.duration, trial.periodicity, @ptrCast(&wave), null);
        if (!hr.failed) return true;
        if (@as(i32, @bitCast(hr)) != @as(i32, @bitCast(audio.AUDCLNT_E_DEVICE_IN_USE))) break;
    }
    refused.kinds |= bit(f.kind);
    refused.hr = hr;
    return false;
}

pub fn choose(device: *audio.IMMDevice, cri: pcm.Format, mask: u32, trial: Trial, refused: *Refused) ?Choice {
    if (opens(device, cri, mask, trial, refused)) return .{ .cri = cri, .device = cri, .mask = mask };
    for (substitutes) |kind| {
        if (kind == cri.kind) continue;
        const f: pcm.Format = .{ .kind = kind, .channels = cri.channels, .rate = cri.rate };
        if (opens(device, f, mask, trial, refused)) return .{ .cri = cri, .device = f, .mask = mask };
    }
    return null;
}

pub fn initialize(client: *const audio.IAudioClient, choice: Choice, flags: u32, duration: i64, periodicity: i64, session: ?*const w32.zig.Guid, original: anytype) HRESULT {
    const wave = pcm.waveWithMask(choice.device, choice.mask);
    const hr = original(client, .EXCLUSIVE, flags, duration, periodicity, @ptrCast(&wave), session);
    if (hr.failed) return hr;
    active = null;
    if (!choice.substituted()) return hr;
    var frames: u32 = 0;
    if (client.GetBufferSize(&frames).failed) return audio.AUDCLNT_E_UNSUPPORTED_FORMAT;
    const bytes = @as(usize, frames) * pcm.blockBytes(choice.cri);
    if (shadow.len < bytes) {
        if (shadow.len > 0) std.heap.page_allocator.free(shadow);
        shadow = std.heap.page_allocator.alloc(u8, bytes) catch {
            shadow = &.{};
            return w32.foundation.E_OUTOFMEMORY;
        };
    }
    active = choice;
    return hr;
}

pub fn shared() void {
    active = null;
}

pub fn bufferFor(device_buffer: [*]u8) [*]u8 {
    if (active == null) return device_buffer;
    real = device_buffer;
    return shadow.ptr;
}

pub fn convert(frames: u32) void {
    const choice = active orelse return;
    const out = real orelse return;
    const samples = @as(usize, frames) * choice.cri.channels;
    for (0..samples) |i| pcm.copySample(choice.cri.kind, shadow.ptr, choice.device.kind, out, i);
    real = null;
}
