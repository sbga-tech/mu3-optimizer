const std = @import("std");
const builtin = @import("builtin");
const w32 = @import("win32");
const hooks = @import("wasapi_hooks.zig");
const pcm = @import("pcm.zig");
const default = @import("enhanced_default.zig");
const mix = @import("enhanced_mix.zig");
const exclusive_format = @import("exclusive_format.zig");

const audio = w32.media.audio;
const com = w32.system.com;
const ole32 = w32.ole32;
const k32 = w32.kernel32;
const cfg = w32.cfgmgr32;
const install = w32.devices.device_and_driver_installation;
const properties = w32.devices.properties;
const HRESULT = w32.zig.HRESULT;

const Policy = struct {
    const cable_hardware_id = "VBAudioVACWDM";
    const copy_buffer_ms = 100;
    const copy_target_steps = 2;
    const copy_settle_seconds = 30;
    const steering_headroom = 2;
    const steering_interval_ms = 1000;
    const max_stayed = 16;
};

const usb_full_speed_clock_tolerance_ppm = 2500;
const max_correction_ppm = Policy.steering_headroom * usb_full_speed_clock_tolerance_ppm;
const process_loopback_min_build = 20348;

const critical_damping = 1.0;
const settled_fraction = 0.02;
const settle_radians = criticalSettleRadians(settled_fraction);
const steering_rate = settle_radians / @as(f64, Policy.copy_settle_seconds);
const proportional_gain = 2 * critical_damping * steering_rate;
const integral_gain = steering_rate * steering_rate;
const steering_interval_seconds = @as(f64, Policy.steering_interval_ms) / ms_per_second;
pub const steering_interval_ms = Policy.steering_interval_ms;
pub const settle_seconds: f64 = Policy.copy_settle_seconds;

fn criticalSettleRadians(remaining: f64) f64 {
    @setEvalBranchQuota(10_000);
    var x: f64 = 1;
    for (0..64) |_| x += ((1 + x) * @exp(-x) - remaining) / (x * @exp(-x));
    return x;
}

pub const Correction = struct { ratio: f64, limited: bool };

pub const Steering = struct {
    clock_term: f64 = 0,

    pub const limit: f64 = @as(f64, max_correction_ppm) / ppm;
    const clock_limit: f64 = @as(f64, usb_full_speed_clock_tolerance_ppm) / ppm;

    pub fn correct(self: *Steering, err_frames: f64, rate: f64) Correction {
        const err = err_frames / rate;
        const level_term = proportional_gain * err;
        if (@abs(level_term) < limit) self.clock_term = std.math.clamp(self.clock_term + integral_gain * err * steering_interval_seconds, -clock_limit, clock_limit);
        const wanted = level_term + self.clock_term;
        const offset = std.math.clamp(wanted, -limit, limit);
        return .{ .ratio = offset, .limited = wanted != offset };
    }
};

pub fn ppmHundredths(ratio: f64) i32 {
    return @intFromFloat(ratio * ppm * 100);
}

const hundred_ns_per_second = 10_000_000;
const ms_per_second = 1000;
const ppm = 1_000_000;
const max_text = default.max_text;
const max_channels = 8;
const interface_prefix = std.unicode.utf8ToUtf16LeStringLiteral("\\\\?\\");

const when_not_engaged: hooks.Outcome = .shared;
const exclusive_alone = [_]Status{ .no_cable, .windows_too_old };

fn standsAlone(s: Status) bool {
    return std.mem.indexOfScalar(Status, &exclusive_alone, s) != null;
}

pub const Status = enum(u32) {
    waiting = 0,
    engaged = 1,
    shared_mode = 2,
    unknown_format = 3,
    format_refused = 4,
    windows_too_old = 5,
    no_cable = 6,
    no_output = 7,
    cable_is_default = 8,
    copy_failed = 9,
    default_switch_failed = 10,
    capture_failed = 11,
    open_failed = 12,
    exclusive_only = 13,
};

pub const State = extern struct {
    status: Status,
    hr: i32,
    build: u32,
    cri: pcm.Format,
    device: pcm.Format,
    cable_rate: u32,
    switch_fail: default.Fail,
    stayed: u32,
    engaged: u32,
    event: default.Event,
    target_changes: u32,
    copying: u32,
    copy_lost_hr: i32,
    copy_lead: i32,
    copy_target: u32,
    copy_ppm_x100: i32,
    copy_dropped: u32,
    copy_refills: u32,
    copy_at_limit: u32,
    speaker_volume_applied: u32,
    mix: mix.State,
    reason: Status,
    refused_kinds: u32,
    refused_hr: i32,
    unlisted_kinds: u32,
    unlisted_hr: i32,
};

const Copy = struct {
    client: *const audio.IAudioClient,
    render: *const audio.IAudioRenderClient,
    buffer: u32,
    target: u32,
    out: pcm.Format,
    channels: u32,
};

var started: std.atomic.Value(bool) = .init(false);
var status: std.atomic.Value(u32) = .init(@intFromEnum(Status.waiting));
var status_hr: std.atomic.Value(i32) = .init(0);
var build: u32 = 0;
var choice: ?exclusive_format.Choice = null;
var choice_on: [max_text:0]u16 = undefined;
var proven: ?exclusive_format.Choice = null;
var proven_on: [max_text:0]u16 = undefined;
var trial: exclusive_format.Trial = .{ .flags = 0, .duration = 0, .periodicity = 0 };
var refused: exclusive_format.Refused = .{};
var switch_fail: default.Fail = .none;
var copying: std.atomic.Value(bool) = .init(false);
var copy: ?Copy = null;
var game: pcm.Format = .{ .kind = .int16, .channels = 2, .rate = 48000 };
var mask: u32 = 0;
var cable_id: [max_text:0]u16 = undefined;
var opened_on: [max_text:0]u16 = undefined;
var reason: std.atomic.Value(u32) = .init(@intFromEnum(Status.waiting));
var stayed_pids: [Policy.max_stayed]u32 = undefined;
var stayed_count: usize = 0;
var copy_lost_hr: std.atomic.Value(i32) = .init(0);
var lead_sum: std.atomic.Value(i64) = .init(0);
var lead_count: std.atomic.Value(u32) = .init(0);
var last_lead: std.atomic.Value(i32) = .init(0);
var correction: std.atomic.Value(i32) = .init(0);
var dropped: std.atomic.Value(u32) = .init(0);
var refills: std.atomic.Value(u32) = .init(0);
var limited: std.atomic.Value(bool) = .init(false);
var step_bits: std.atomic.Value(u64) = .init(@bitCast(@as(f64, 1)));
var reopened: ?*const hooks.Client = null;

var window: [4][max_channels]f32 = std.mem.zeroes([4][max_channels]f32);
var position: f64 = 0;

fn code(hr: HRESULT) i32 {
    return @bitCast(hr);
}

extern "ntdll" fn RtlGetVersion(info: *w32.system.system_information.OSVERSIONINFOW) callconv(.winapi) i32;

fn windowsBuild() u32 {
    var info = std.mem.zeroes(w32.system.system_information.OSVERSIONINFOW);
    info.dwOSVersionInfoSize = @sizeOf(@TypeOf(info));
    if (RtlGetVersion(&info) != 0) return 0;
    return info.dwBuildNumber;
}

fn equalIgnoringCase(a: []const u16, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (x > 0x7F or std.ascii.toLower(@intCast(x)) != std.ascii.toLower(y)) return false;
    }
    return true;
}

fn devnodeHasHardwareId(instance: [*:0]u16) bool {
    var node: u32 = 0;
    if (cfg.CM_Locate_DevNodeW(&node, instance, install.CM_LOCATE_DEVNODE_NORMAL) != .CR_SUCCESS) return false;
    var ids: [max_text]u16 = undefined;
    var size: u32 = @sizeOf(@TypeOf(ids));
    var kind: properties.DEVPROPTYPE = .EMPTY;
    if (cfg.CM_Get_DevNode_PropertyW(node, &properties.DEVPKEY_Device_HardwareIds, &kind, @ptrCast(&ids), &size, 0) != .CR_SUCCESS) return false;
    if (kind != .STRING_LIST) return false;
    const units = size / @sizeOf(u16);
    var it = std.mem.splitScalar(u16, ids[0..units], 0);
    while (it.next()) |id| {
        if (equalIgnoringCase(id, Policy.cable_hardware_id)) return true;
    }
    return false;
}

pub fn isCable(device: *audio.IMMDevice) bool {
    var raw: *anyopaque = undefined;
    if (device.Activate(audio.IID_IDeviceTopology, com.CLSCTX_ALL, null, &raw).failed) return false;
    const topology: *audio.IDeviceTopology = @ptrCast(@alignCast(raw));
    defer _ = topology.IUnknown.Release();
    var connector: ?*audio.IConnector = null;
    if (topology.GetConnector(0, &connector).failed) return false;
    const plug = connector orelse return false;
    defer _ = plug.IUnknown.Release();
    var connected: ?[*:0]u16 = null;
    if (plug.GetDeviceIdConnectedTo(&connected).failed) return false;
    const id = connected orelse return false;
    defer ole32.CoTaskMemFree(id);
    const whole = std.mem.span(id);
    const at = std.mem.indexOf(u16, whole, interface_prefix) orelse return false;
    var instance: [max_text:0]u16 = undefined;
    var size: u32 = @sizeOf(@TypeOf(instance));
    var kind: properties.DEVPROPTYPE = .EMPTY;
    if (cfg.CM_Get_Device_Interface_PropertyW(whole[at..].ptr, &properties.DEVPKEY_Device_InstanceId, &kind, @ptrCast(&instance), &size, 0) != .CR_SUCCESS) return false;
    if (kind != .STRING) return false;
    instance[max_text] = 0;
    return devnodeHasHardwareId(&instance);
}

fn storeId(device: *audio.IMMDevice, out: *[max_text:0]u16) bool {
    var id: ?[*:0]u16 = null;
    if (device.GetId(&id).failed) return false;
    const text = id orelse return false;
    defer ole32.CoTaskMemFree(text);
    const span = std.mem.span(text);
    if (span.len >= max_text) return false;
    @memcpy(out[0..span.len], span);
    out[span.len] = 0;
    return true;
}

fn activateClient(device: *audio.IMMDevice, hr: *HRESULT) ?*audio.IAudioClient {
    var raw: *anyopaque = undefined;
    hr.* = device.Activate(audio.IID_IAudioClient, com.CLSCTX_ALL, null, &raw);
    if (hr.failed) return null;
    return @ptrCast(@alignCast(raw));
}

fn sameId(a: [*:0]const u16, b: [*:0]const u16) bool {
    return std.mem.eql(u16, std.mem.span(a), std.mem.span(b));
}

fn copyId(out: *[max_text:0]u16, id: [*:0]const u16) void {
    const span = std.mem.span(id);
    const n = @min(span.len, max_text);
    @memcpy(out[0..n], span[0..n]);
    out[n] = 0;
}

fn currentTarget() [*:0]const u16 {
    return if (default.isEngaged()) default.targetId() else &opened_on;
}

fn prove(device: *audio.IMMDevice, found: *exclusive_format.Refused) ?exclusive_format.Choice {
    const chosen = exclusive_format.choose(device, game, mask, trial, found) orelse return null;
    if (!storeId(device, &proven_on)) return null;
    proven = chosen;
    return chosen;
}

fn listed(_: *audio.IMMDeviceEnumerator, device: *audio.IMMDevice) bool {
    return exclusive_format.listed(device, game, mask);
}

fn usable(_: *audio.IMMDeviceEnumerator, device: *audio.IMMDevice) bool {
    var ignored: exclusive_format.Refused = .{};
    return prove(device, &ignored) != null;
}

fn reopenChoice() ?exclusive_format.Choice {
    const current = currentTarget();
    if (choice) |c| if (sameId(current, &choice_on)) return c;
    if (proven) |p| if (sameId(current, &proven_on)) return p;
    const init = ole32.CoInitializeEx(null, com.COINIT_MULTITHREADED);
    defer if (!init.failed) ole32.CoUninitialize();
    var raw: *anyopaque = undefined;
    if (ole32.CoCreateInstance(audio.CLSID_MMDeviceEnumerator, null, com.CLSCTX_ALL, audio.IID_IMMDeviceEnumerator, &raw).failed) return null;
    const enumerator: *audio.IMMDeviceEnumerator = @ptrCast(@alignCast(raw));
    defer _ = enumerator.IUnknown.Release();
    var endpoint: ?*audio.IMMDevice = null;
    if (enumerator.GetDevice(current, &endpoint).failed) return null;
    const device = endpoint orelse return null;
    defer _ = device.IUnknown.Release();
    var ignored: exclusive_format.Refused = .{};
    return prove(device, &ignored);
}

fn openCopy(device: *audio.IMMDevice, hr: *HRESULT) ?Copy {
    const client = activateClient(device, hr) orelse return null;
    var keep = false;
    defer if (!keep) {
        _ = client.IUnknown.Release();
    };
    var found: ?*audio.WAVEFORMATEX = null;
    hr.* = client.GetMixFormat(&found);
    if (hr.failed) return null;
    const mix_format = found orelse return null;
    defer ole32.CoTaskMemFree(mix_format);
    const out = pcm.ofMix(mix_format) orelse {
        hr.* = audio.AUDCLNT_E_UNSUPPORTED_FORMAT;
        return null;
    };
    if (out.channels < 2) {
        hr.* = audio.AUDCLNT_E_UNSUPPORTED_FORMAT;
        return null;
    }
    hr.* = client.Initialize(.SHARED, 0, Policy.copy_buffer_ms * (hundred_ns_per_second / ms_per_second), 0, mix_format, null);
    if (hr.failed) return null;
    var buffer: u32 = 0;
    hr.* = client.GetBufferSize(&buffer);
    if (hr.failed) return null;
    var step: i64 = 0;
    var minimum: i64 = 0;
    hr.* = client.GetDevicePeriod(&step, &minimum);
    if (hr.failed) return null;
    var raw: *anyopaque = undefined;
    hr.* = client.GetService(audio.IID_IAudioRenderClient, &raw);
    if (hr.failed) return null;
    const step_frames: u32 = @intCast(@divTrunc(step * out.rate, hundred_ns_per_second));
    keep = true;
    return .{
        .client = client,
        .render = @ptrCast(@alignCast(raw)),
        .buffer = buffer,
        .target = @min(step_frames * Policy.copy_target_steps, buffer / 2),
        .out = out,
        .channels = if (out.channels >= game.channels) game.channels else 2,
    };
}

fn openCopyOnCable(enumerator: *audio.IMMDeviceEnumerator, any_cable: *bool, hr: *HRESULT) ?Copy {
    var found: ?*audio.IMMDeviceCollection = null;
    if (enumerator.EnumAudioEndpoints(.eRender, audio.DEVICE_STATE_ACTIVE, &found).failed) return null;
    const collection = found orelse return null;
    defer _ = collection.IUnknown.Release();
    var count: u32 = 0;
    if (collection.GetCount(&count).failed) return null;
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        var item: ?*audio.IMMDevice = null;
        if (collection.Item(i, &item).failed) continue;
        const device = item orelse continue;
        defer _ = device.IUnknown.Release();
        if (!isCable(device)) continue;
        any_cable.* = true;
        const opened_copy = openCopy(device, hr) orelse continue;
        if (!storeId(device, &cable_id)) continue;
        return opened_copy;
    }
    return null;
}

fn setStatus(s: Status, hr: HRESULT) void {
    status_hr.store(code(hr), .release);
    status.store(@intFromEnum(s), .release);
}

fn currentStatus() Status {
    return @enumFromInt(status.load(.acquire));
}

pub fn start() i32 {
    if (builtin.os.tag != .windows) return hooks.ERR_UNSUPPORTED;
    if (started.swap(true, .acq_rel)) return hooks.ERR_OK;
    const installed = hooks.install();
    if (installed != hooks.ERR_OK) return installed;
    hooks.exclusive = .{
        .open_exclusive = openExclusive,
        .shared_opened = sharedOpened,
        .invalidated = invalidated,
        .release = release,
        .default_endpoint = default.defaultEndpoint,
        .notification_client = default.notificationClient,
    };
    return hooks.ERR_OK;
}

fn sharedOpened() void {
    if (currentStatus() == .waiting) setStatus(.shared_mode, HRESULT.fromInt(0));
}

fn engage(target: *audio.IMMDevice, enumerator: *audio.IMMDeviceEnumerator) Status {
    var hr = HRESULT.fromInt(0);
    if (isCable(target)) return .cable_is_default;
    if (!storeId(target, &opened_on)) return .no_output;
    build = windowsBuild();
    if (build < process_loopback_min_build) return .windows_too_old;
    var any_cable = false;
    const stream = openCopyOnCable(enumerator, &any_cable, &hr) orelse {
        status_hr.store(code(hr), .release);
        return if (any_cable) .copy_failed else .no_cable;
    };
    switch_fail = default.engage(enumerator, &opened_on, &cable_id, listed, usable, isCable);
    if (switch_fail != .none) {
        _ = stream.client.IUnknown.Release();
        return .default_switch_failed;
    }
    stayed_count = default.waitOthersLeave(enumerator, &opened_on, &stayed_pids);
    hr = mix.start(&cable_id, game, target);
    if (hr.failed) {
        status_hr.store(code(hr), .release);
        default.bail(.none);
        _ = stream.client.IUnknown.Release();
        return .capture_failed;
    }
    hr = stream.client.Start();
    if (hr.failed) {
        status_hr.store(code(hr), .release);
        mix.stop();
        default.bail(.none);
        return .copy_failed;
    }
    copy = stream;
    copying.store(true, .release);
    position = 0;
    step_bits.store(@bitCast(@as(f64, @floatFromInt(game.rate)) / @as(f64, @floatFromInt(stream.out.rate))), .release);
    const steering = std.Thread.spawn(.{}, steer, .{}) catch null;
    if (steering) |t| t.detach();
    return .engaged;
}

fn openExclusive(client: *const hooks.Client, open: hooks.Open) hooks.Outcome {
    const parsed = exclusive_format.parse(open.format) orelse {
        if (currentStatus() == .waiting) setStatus(.unknown_format, HRESULT.fromInt(0));
        return when_not_engaged;
    };
    const now = currentStatus();
    const first = now == .waiting;
    if (!first and now != .exclusive_only and (now != .engaged or !default.isEngaged())) return when_not_engaged;
    trial = .{ .flags = open.flags, .duration = open.duration, .periodicity = open.periodicity };
    var alone = false;
    const chosen = if (first) chosen: {
        game = parsed.format;
        mask = parsed.mask;
        const init = ole32.CoInitializeEx(null, com.COINIT_MULTITHREADED);
        defer if (!init.failed) ole32.CoUninitialize();
        var raw: *anyopaque = undefined;
        const created = ole32.CoCreateInstance(audio.CLSID_MMDeviceEnumerator, null, com.CLSCTX_ALL, audio.IID_IMMDeviceEnumerator, &raw);
        if (created.failed) {
            setStatus(.no_output, created);
            return when_not_engaged;
        }
        const enumerator: *audio.IMMDeviceEnumerator = @ptrCast(@alignCast(raw));
        defer _ = enumerator.IUnknown.Release();
        var endpoint: ?*audio.IMMDevice = null;
        _ = enumerator.GetDefaultAudioEndpoint(.eRender, .eConsole, &endpoint);
        const target = endpoint orelse {
            setStatus(.no_output, HRESULT.fromInt(0));
            return when_not_engaged;
        };
        defer _ = target.IUnknown.Release();
        if (!exclusive_format.listed(target, game, mask)) {
            setStatus(.format_refused, HRESULT.fromInt(0));
            return .shared;
        }
        const result = engage(target, enumerator);
        alone = standsAlone(result);
        if (result != .engaged and !alone) {
            status.store(@intFromEnum(result), .release);
            return when_not_engaged;
        }
        var found: exclusive_format.Refused = .{};
        const picked = prove(target, &found);
        refused = found;
        const c = picked orelse {
            setStatus(if (found.kinds != 0) .open_failed else .format_refused, found.hr);
            bailOut();
            return .shared;
        };
        if (alone) reason.store(@intFromEnum(result), .release);
        break :chosen c;
    } else reopenChoice() orelse {
        if (now == .exclusive_only) setStatus(.format_refused, HRESULT.fromInt(0)) else bailOut();
        return .shared;
    };
    const hr = exclusive_format.initialize(client, chosen, open.flags, open.duration, open.periodicity, open.session, hooks.initializeExclusive);
    if (hr.failed) {
        setStatus(.open_failed, hr);
        bailOut();
        return .shared;
    }
    choice = chosen;
    copyId(&choice_on, currentTarget());
    if (first) setStatus(if (alone) .exclusive_only else .engaged, HRESULT.fromInt(0));
    return .{ .opened = hr };
}

fn bailOut() void {
    stopCopy(HRESULT.fromInt(0));
    mix.stop();
    default.bail(.none);
}

fn invalidated(client: *const hooks.Client) void {
    if (reopened == client or !default.isEngaged()) return;
    reopened = client;
    default.requestReopen();
}

pub fn exit() void {
    default.restoreNow();
}

fn stopCopy(hr: HRESULT) void {
    if (!copying.swap(false, .acq_rel)) return;
    copy_lost_hr.store(code(hr), .release);
    if (copy) |c| _ = c.client.Stop();
}

fn hermite(a: f32, b: f32, c: f32, d: f32, t: f32) f32 {
    const c1 = 0.5 * (c - a);
    const c2 = a - 2.5 * b + 2 * c - 0.5 * d;
    const c3 = 0.5 * (d - a) + 1.5 * (b - c);
    return ((c3 * t + c2) * t + c1) * t + b;
}

const Channel = struct {
    const front_left = 0;
    const front_right = 1;
    const center = 2;
    const back_left = 4;
    const back_right = 5;
};

const downmix_gain: f32 = std.math.sqrt1_2;

fn frameOf(data: ?[*]const u8, index: usize, channels: u32) [max_channels]f32 {
    var f = std.mem.zeroes([max_channels]f32);
    const bytes = data orelse return f;
    const base = index * game.channels;
    if (channels >= game.channels) {
        for (0..game.channels) |c| f[c] = pcm.read(game.kind, bytes, base + c);
        return f;
    }
    f[0] = pcm.read(game.kind, bytes, base + Channel.front_left);
    f[1] = pcm.read(game.kind, bytes, base + Channel.front_right);
    if (game.channels > Channel.back_right) {
        const center = pcm.read(game.kind, bytes, base + Channel.center);
        f[0] += downmix_gain * (center + pcm.read(game.kind, bytes, base + Channel.back_left));
        f[1] += downmix_gain * (center + pcm.read(game.kind, bytes, base + Channel.back_right));
    }
    return f;
}

fn outputsFor(frames: u32, step: f64) u32 {
    if (@as(f64, @floatFromInt(frames)) <= position) return 0;
    return @intFromFloat(@ceil((@as(f64, @floatFromInt(frames)) - position) / step));
}

fn write(data: ?[*]const u8, frames: u32, silent: bool, queued: ?u32) void {
    if (!copying.load(.acquire)) return;
    const c = copy orelse return;
    var padding: u32 = 0;
    var hr = c.client.GetCurrentPadding(&padding);
    if (hr.failed) return stopCopy(hr);
    if (padding == 0 and c.target > 0) {
        var fill: ?*u8 = null;
        if (c.render.GetBuffer(c.target, &fill).failed or c.render.ReleaseBuffer(c.target, @intCast(@intFromEnum(audio.AUDCLNT_BUFFERFLAGS_SILENT))).failed) return stopCopy(hr);
        padding = c.target;
        _ = refills.fetchAdd(1, .monotonic);
    }
    const step: f64 = @bitCast(step_bits.load(.acquire));
    const wanted = outputsFor(frames, step);
    const fit = @min(wanted, c.buffer - padding);
    if (fit < wanted) _ = dropped.fetchAdd(wanted - fit, .monotonic);
    var out: ?*u8 = null;
    hr = c.render.GetBuffer(fit, &out);
    if (hr.failed) return stopCopy(hr);
    const dst: [*]u8 = if (out) |o| @ptrCast(o) else return stopCopy(hr);
    const source: ?[*]const u8 = if (silent) null else data;
    var produced: u32 = 0;
    for (0..frames) |i| {
        window[0] = window[1];
        window[1] = window[2];
        window[2] = window[3];
        window[3] = frameOf(source, i, c.channels);
        while (position < 1) : (position += step) {
            if (produced < fit) {
                const t: f32 = @floatCast(position);
                const base = @as(usize, produced) * c.out.channels;
                for (0..c.out.channels) |ch| {
                    const value = if (ch < c.channels) hermite(window[0][ch], window[1][ch], window[2][ch], window[3][ch], t) else 0;
                    _ = pcm.write(c.out.kind, dst, base + ch, value);
                }
            }
            produced += 1;
        }
        position -= 1;
    }
    hr = c.render.ReleaseBuffer(fit, 0);
    if (hr.failed) return stopCopy(hr);
    const on_speakers = queued orelse return;
    const cable_per_game = @as(f64, @floatFromInt(c.out.rate)) / @as(f64, @floatFromInt(game.rate));
    const lead = @as(f64, @floatFromInt(padding + fit)) - @as(f64, @floatFromInt(on_speakers + frames)) * cable_per_game;
    _ = lead_sum.fetchAdd(@intFromFloat(@round(lead)), .monotonic);
    _ = lead_count.fetchAdd(1, .monotonic);
}

fn release(data: ?[*]u8, frames: u32, silent: bool, queued: ?u32) bool {
    if (!default.isEngaged()) return false;
    write(data, frames, silent, queued);
    return mix.add(data, frames, game, silent);
}

fn steer() void {
    const c = copy.?;
    var steering: Steering = .{};
    const base = @as(f64, @floatFromInt(game.rate)) / @as(f64, @floatFromInt(c.out.rate));
    while (copying.load(.acquire)) {
        k32.Sleep(Policy.steering_interval_ms);
        const count = lead_count.swap(0, .acq_rel);
        const sum = lead_sum.swap(0, .acq_rel);
        if (count == 0) continue;
        const lead = @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(count));
        last_lead.store(@intFromFloat(@round(lead)), .release);
        const result = steering.correct(lead - @as(f64, @floatFromInt(c.target)), @floatFromInt(c.out.rate));
        step_bits.store(@bitCast(base * (1 + result.ratio)), .release);
        correction.store(ppmHundredths(result.ratio), .release);
        if (result.limited) limited.store(true, .release);
    }
}

pub fn state(out: *State) void {
    const c = copy;
    const chosen = choice;
    out.* = .{
        .status = currentStatus(),
        .hr = status_hr.load(.acquire),
        .build = build,
        .cri = if (chosen) |v| v.cri else game,
        .device = if (chosen) |v| v.device else game,
        .cable_rate = if (c) |v| v.out.rate else 0,
        .switch_fail = switch_fail,
        .stayed = @intCast(stayed_count),
        .engaged = @intFromBool(default.isEngaged()),
        .event = default.lastEvent(),
        .target_changes = default.targetChanges(),
        .copying = @intFromBool(copying.load(.acquire)),
        .copy_lost_hr = copy_lost_hr.load(.acquire),
        .copy_lead = last_lead.load(.acquire),
        .copy_target = if (c) |v| v.target else 0,
        .copy_ppm_x100 = correction.load(.acquire),
        .copy_dropped = dropped.load(.acquire),
        .copy_refills = refills.load(.acquire),
        .copy_at_limit = @intFromBool(limited.load(.acquire)),
        .speaker_volume_applied = @intFromBool(mix.appliesSpeakerVolume()),
        .mix = undefined,
        .reason = @enumFromInt(reason.load(.acquire)),
        .refused_kinds = refused.kinds,
        .refused_hr = code(refused.hr),
        .unlisted_kinds = refused.unlisted_kinds,
        .unlisted_hr = code(refused.unlisted_hr),
    };
    mix.state(&out.mix);
}

pub const Text = enum(u32) {
    target = 0,
    stayed = 1,
    cable = 2,
    cut_program = 3,
};

fn friendlyName(enumerator: *audio.IMMDeviceEnumerator, id: [*:0]const u16, out: []u16) usize {
    var endpoint: ?*audio.IMMDevice = null;
    if (enumerator.GetDevice(id, &endpoint).failed) return 0;
    const device = endpoint orelse return 0;
    defer _ = device.IUnknown.Release();
    var found: ?*w32.ui.shell.properties_system.IPropertyStore = null;
    if (device.OpenPropertyStore(com.STGM_READ, &found).failed) return 0;
    const store = found orelse return 0;
    defer _ = store.IUnknown.Release();
    const key: w32.ui.shell.properties_system.PROPERTYKEY = .{ .fmtid = w32.zig.Guid.initString("a45c254e-df1c-4efd-8020-67d146a850e0"), .pid = 14 };
    var value = std.mem.zeroes(com.structured_storage.PROPVARIANT);
    if (store.GetValue(&key, &value).failed) return 0;
    const raw: *const extern struct { vt: u16, r: [3]u16, text: ?[*:0]u16 } = @ptrCast(&value);
    const text = raw.text orelse return 0;
    defer ole32.CoTaskMemFree(text);
    const span = std.mem.span(text);
    const n = @min(span.len, out.len);
    @memcpy(out[0..n], span[0..n]);
    return n;
}

fn processName(pid: u32, out: []u16) usize {
    const process = k32.OpenProcess(w32.system.threading.PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) orelse return 0;
    defer _ = k32.CloseHandle(process);
    var path: [max_text]u16 = undefined;
    var size: u32 = max_text;
    if (k32.QueryFullProcessImageNameW(process, .WIN32, @ptrCast(&path), &size) == 0) return 0;
    const whole = path[0..size];
    const name = if (std.mem.lastIndexOfScalar(u16, whole, '\\')) |at| whole[at + 1 ..] else whole;
    const n = @min(name.len, out.len);
    @memcpy(out[0..n], name[0..n]);
    return n;
}

fn defaultName(enumerator: *audio.IMMDeviceEnumerator, out: []u16) usize {
    var endpoint: ?*audio.IMMDevice = null;
    if (enumerator.GetDefaultAudioEndpoint(.eRender, .eConsole, &endpoint).failed) return 0;
    const device = endpoint orelse return 0;
    defer _ = device.IUnknown.Release();
    var id: ?[*:0]u16 = null;
    if (device.GetId(&id).failed) return 0;
    const text = id orelse return 0;
    defer ole32.CoTaskMemFree(text);
    return friendlyName(enumerator, text, out);
}

pub fn describe(which: Text, out: [*]u16, capacity: u32) u32 {
    if (capacity == 0) return 0;
    const room = out[0 .. capacity - 1];
    var used: usize = 0;
    const init = ole32.CoInitializeEx(null, com.COINIT_MULTITHREADED);
    defer if (!init.failed) ole32.CoUninitialize();
    var raw: *anyopaque = undefined;
    if (!ole32.CoCreateInstance(audio.CLSID_MMDeviceEnumerator, null, com.CLSCTX_ALL, audio.IID_IMMDeviceEnumerator, &raw).failed) {
        const enumerator: *audio.IMMDeviceEnumerator = @ptrCast(@alignCast(raw));
        defer _ = enumerator.IUnknown.Release();
        switch (which) {
            .target => used = if (currentStatus() == .exclusive_only)
                friendlyName(enumerator, &opened_on, room)
            else if (default.targetId()[0] != 0)
                friendlyName(enumerator, default.targetId(), room)
            else
                defaultName(enumerator, room),
            .cable => used = friendlyName(enumerator, &cable_id, room),
            .stayed => for (stayed_pids[0..stayed_count]) |pid| {
                if (used > 0 and used + 2 < room.len) {
                    room[used] = ',';
                    room[used + 1] = ' ';
                    used += 2;
                }
                used += processName(pid, room[used..]);
            },
            .cut_program => used = processName(mix.lastCutPid(), room),
        }
    }
    out[used] = 0;
    return @intCast(used);
}
