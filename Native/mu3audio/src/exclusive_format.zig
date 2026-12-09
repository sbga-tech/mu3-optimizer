const std = @import("std");
const w32 = @import("win32");
const pcm = @import("pcm.zig");
const hooks = @import("wasapi_hooks.zig");

const audio = w32.media.audio;
const ole32 = w32.ole32;
const HRESULT = w32.zig.HRESULT;

const substitutes = [_]pcm.Kind{ .int32, .int24packed, .float32, .int24in32, .int16 };
const opens_with_preemption = 2;

pub const Choice = struct {
    cri: pcm.Format,
    device: pcm.Format,
    mask: u32,
    remix: ?pcm.Remix,

    pub fn substituted(self: Choice) bool {
        return self.cri.kind != self.device.kind or self.remix != null;
    }
};

const Candidate = struct {
    layout: pcm.Layout,
    remix: ?pcm.Remix,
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

fn speakerSetup(device: *audio.IMMDevice, cri: pcm.Format, mask: u32) ?Candidate {
    const client = activate(device) orelse return null;
    defer _ = client.IUnknown.Release();
    var found: ?*audio.WAVEFORMATEX = null;
    if (client.GetMixFormat(&found).failed) return null;
    const mix = found orelse return null;
    defer ole32.CoTaskMemFree(mix);
    const setup = parse(mix) orelse return null;
    if (setup.format.channels == cri.channels) return null;
    const layout: pcm.Layout = .{ .channels = setup.format.channels, .mask = setup.mask };
    const remix = pcm.Remix.init(.{ .channels = cri.channels, .mask = mask }, layout) orelse return null;
    return .{ .layout = layout, .remix = remix };
}

fn speakerSetupFirstWhenFewer(device: *audio.IMMDevice, cri: pcm.Format, mask: u32) [2]?Candidate {
    const game: Candidate = .{ .layout = .{ .channels = cri.channels, .mask = mask }, .remix = null };
    const setup = speakerSetup(device, cri, mask) orelse return .{ game, null };
    return if (setup.layout.channels < cri.channels) .{ setup, game } else .{ game, setup };
}

fn kindsFrom(first: pcm.Kind) [substitutes.len]pcm.Kind {
    var order: [substitutes.len]pcm.Kind = undefined;
    order[0] = first;
    var n: usize = 1;
    for (substitutes) |kind| {
        if (kind == first) continue;
        order[n] = kind;
        n += 1;
    }
    return order;
}

pub fn listed(device: *audio.IMMDevice, cri: pcm.Format, mask: u32) bool {
    const order = speakerSetupFirstWhenFewer(device, cri, mask);
    const client = activate(device) orelse return false;
    defer _ = client.IUnknown.Release();
    for (order) |candidate| {
        const c = candidate orelse continue;
        for (kindsFrom(cri.kind)) |kind| {
            if (lists(client, .{ .kind = kind, .channels = c.layout.channels, .rate = cri.rate }, c.layout.mask)) return true;
        }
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
    for (speakerSetupFirstWhenFewer(device, cri, mask)) |candidate| {
        const c = candidate orelse continue;
        for (kindsFrom(cri.kind)) |kind| {
            const f: pcm.Format = .{ .kind = kind, .channels = c.layout.channels, .rate = cri.rate };
            if (opens(device, f, c.layout.mask, trial, refused)) return .{ .cri = cri, .device = f, .mask = c.layout.mask, .remix = c.remix };
        }
    }
    return null;
}

pub fn initialize(client: *const audio.IAudioClient, choice: Choice, flags: u32, duration: i64, periodicity: i64, session: ?*const w32.zig.Guid, original: anytype) HRESULT {
    const wave = pcm.waveWithMask(choice.device, choice.mask);
    var hr = HRESULT.fromInt(0);
    for (0..opens_with_preemption) |_| {
        hr = original(client, .EXCLUSIVE, flags, duration, periodicity, @ptrCast(&wave), session);
        if (@as(i32, @bitCast(hr)) != @as(i32, @bitCast(audio.AUDCLNT_E_DEVICE_IN_USE))) break;
    }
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

pub fn register() void {
    hooks.format = .{ .shared = shared, .buffer = bufferFor, .convert = convert };
}

fn shared() void {
    active = null;
}

fn bufferFor(device_buffer: [*]u8) [*]u8 {
    if (active == null) return device_buffer;
    real = device_buffer;
    return shadow.ptr;
}

fn convert(frames: u32) void {
    const choice = if (active) |*c| c else return;
    const out = real orelse return;
    real = null;
    const remix = if (choice.remix) |*r| r else {
        const samples = @as(usize, frames) * choice.cri.channels;
        for (0..samples) |i| pcm.copySample(choice.cri.kind, shadow.ptr, choice.device.kind, out, i);
        return;
    };
    for (0..frames) |frame| {
        const mixed = remix.frame(choice.cri.kind, shadow.ptr, frame);
        const base = frame * choice.device.channels;
        for (0..choice.device.channels) |c| _ = pcm.write(choice.device.kind, out, base + c, mixed[c]);
    }
}
