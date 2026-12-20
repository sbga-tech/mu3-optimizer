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
    const copy_buffer_ms = 200;
    const packet_frames = 256;
    const packet_count = 128;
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
    period: u32,
    cable_per_game: f64,
    out: pcm.Format,
    remix: pcm.Remix,

    fn releaseClients(self: *const Copy) void {
        _ = self.render.IUnknown.Release();
        _ = self.client.IUnknown.Release();
    }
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
var cable_rate: std.atomic.Value(u32) = .init(0);
var wake_copy: w32.foundation.HANDLE = undefined;
var counter_rate: i64 = 0;
const Packet = struct {
    bytes: [Policy.packet_frames * pcm.max_channels * @sizeOf(f32)]u8,
    frames: u32,
    silent: bool,
    queued: ?u32,
    submitted: i64,
};
var packets: [Policy.packet_count]Packet = undefined;
var published: std.atomic.Value(u64) = .init(0);
var consumed: std.atomic.Value(u64) = .init(0);
var waiting_for_audio: std.atomic.Value(bool) = .init(false);
var game: pcm.Format = .{ .kind = .int16, .channels = 2, .rate = 48000 };
var mask: u32 = 0;
var cable_id: [max_text:0]u16 = undefined;
var opened_on: [max_text:0]u16 = undefined;
var reason: std.atomic.Value(u32) = .init(@intFromEnum(Status.waiting));
var stayed_pids: [Policy.max_stayed]u32 = undefined;
var stayed_count: usize = 0;
var copy_lost_hr: std.atomic.Value(i32) = .init(0);
const LeadWindow = struct {
    sum: i64 = 0,
    count: u32 = 0,
    minimum: i32 = std.math.maxInt(i32),
};

var lead_window: LeadWindow = .{};
var copy_goal: std.atomic.Value(u32) = .init(0);
var last_lead: std.atomic.Value(i32) = .init(0);
var correction: std.atomic.Value(i32) = .init(0);
var dropped: std.atomic.Value(u32) = .init(0);
var refills: std.atomic.Value(u32) = .init(0);
var limited: std.atomic.Value(bool) = .init(false);
var resample_step: f64 = 1;
var reopened: ?*const hooks.Client = null;

var window: [4][pcm.max_channels]f32 = std.mem.zeroes([4][pcm.max_channels]f32);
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
    const cable = exclusive_format.parse(mix_format) orelse {
        hr.* = audio.AUDCLNT_E_UNSUPPORTED_FORMAT;
        return null;
    };
    const out = cable.format;
    const remix = pcm.Remix.init(.{ .channels = game.channels, .mask = mask }, .{ .channels = out.channels, .mask = cable.mask }) orelse {
        hr.* = audio.AUDCLNT_E_UNSUPPORTED_FORMAT;
        return null;
    };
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
        .period = step_frames,
        .cable_per_game = @as(f64, @floatFromInt(out.rate)) / @as(f64, @floatFromInt(game.rate)),
        .out = out,
        .remix = remix,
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
        if (!storeId(device, &cable_id)) {
            opened_copy.releaseClients();
            continue;
        }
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
    exclusive_format.register();
    hooks.exclusive = .{
        .open_exclusive = openExclusive,
        .shared_opened = sharedOpened,
        .invalidated = invalidated,
        .release = release,
        .publish = publish,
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
    const recorded = startRecording();
    if (recorded != .engaged) return recorded;
    switch_fail = default.engage(enumerator, &opened_on, &cable_id, listed, usable, isCable);
    if (switch_fail != .none) {
        stopCopy(HRESULT.fromInt(0));
        return .default_switch_failed;
    }
    stayed_count = default.waitOthersLeave(enumerator, &opened_on, &stayed_pids);
    hr = mix.start(&cable_id, game, target);
    if (hr.failed) {
        status_hr.store(code(hr), .release);
        default.bail(.none);
        stopCopy(HRESULT.fromInt(0));
        return .capture_failed;
    }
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
        if (first or now == .exclusive_only) setStatus(.open_failed, hr) else status_hr.store(code(hr), .release);
        bailOut();
        return .shared;
    }
    choice = chosen;
    reopened = null;
    copyId(&choice_on, currentTarget());
    if (first) setStatus(if (alone) .exclusive_only else .engaged, HRESULT.fromInt(0));
    return .{ .opened = .{ .result = hr, .stride = pcm.blockBytes(chosen.device) } };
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
    stopCopy(HRESULT.fromInt(0));
    default.leave();
}

fn stopCopy(hr: HRESULT) void {
    if (hr.failed) copy_lost_hr.store(code(hr), .release);
    copying.store(false, .release);
}

const Startup = struct {
    ready: w32.foundation.HANDLE,
    result: Status = .copy_failed,
};

fn startRecording() Status {
    const ready = k32.CreateEventW(null, 0, 0, null) orelse return .copy_failed;
    defer _ = k32.CloseHandle(ready);
    var startup = Startup{ .ready = ready };
    const thread = std.Thread.spawn(.{}, record, .{&startup}) catch return .copy_failed;
    _ = k32.WaitForSingleObject(ready, std.math.maxInt(u32));
    thread.detach();
    return startup.result;
}

fn recordingStream(hr: *HRESULT, any_cable: *bool) ?Copy {
    var raw: *anyopaque = undefined;
    hr.* = ole32.CoCreateInstance(audio.CLSID_MMDeviceEnumerator, null, com.CLSCTX_ALL, audio.IID_IMMDeviceEnumerator, &raw);
    if (hr.failed) return null;
    const enumerator: *audio.IMMDeviceEnumerator = @ptrCast(@alignCast(raw));
    defer _ = enumerator.IUnknown.Release();
    return openCopyOnCable(enumerator, any_cable, hr);
}

fn record(startup: *Startup) void {
    var notified = false;
    defer if (!notified) {
        _ = k32.SetEvent(startup.ready);
    };
    var hr = ole32.CoInitializeEx(null, com.COINIT_MULTITHREADED);
    if (hr.failed) return status_hr.store(code(hr), .release);
    defer ole32.CoUninitialize();
    var any_cable = false;
    const stream = recordingStream(&hr, &any_cable) orelse {
        status_hr.store(code(hr), .release);
        if (!any_cable and !hr.failed) startup.result = .no_cable;
        return;
    };
    defer stream.releaseClients();
    wake_copy = k32.CreateEventW(null, 0, 0, null) orelse return;
    defer {
        hooks.lock();
        _ = k32.CloseHandle(wake_copy);
        hooks.unlock();
    }
    hr = stream.client.Start();
    if (hr.failed) return status_hr.store(code(hr), .release);
    defer _ = stream.client.Stop();
    var frequency: w32.foundation.LARGE_INTEGER = .{ .QuadPart = 0 };
    _ = k32.QueryPerformanceFrequency(&frequency);
    counter_rate = frequency.QuadPart;
    cable_rate.store(stream.out.rate, .release);
    copy_goal.store(stream.target, .release);
    resample_step = 1 / stream.cable_per_game;
    copying.store(true, .release);
    startup.result = .engaged;
    notified = true;
    _ = k32.SetEvent(startup.ready);
    steer(&stream);
}

fn timestamp() i64 {
    var ticks: w32.foundation.LARGE_INTEGER = .{ .QuadPart = 0 };
    _ = k32.QueryPerformanceCounter(&ticks);
    return ticks.QuadPart;
}

fn stage(data: ?[*]const u8, frames: u32, silent: bool) u32 {
    if (frames == 0 or !copying.load(.acquire)) return 0;
    var next = published.load(.monotonic);
    const needed = std.math.divCeil(u64, frames, Policy.packet_frames) catch unreachable;
    if (next - consumed.load(.acquire) + needed > packets.len) {
        _ = dropped.fetchAdd(@intCast(@as(u64, frames) * cable_rate.load(.monotonic) / game.rate), .monotonic);
        return 0;
    }
    const stride = pcm.blockBytes(game);
    var offset: u32 = 0;
    while (offset < frames) : (next += 1) {
        const p = &packets[next % packets.len];
        p.frames = @min(frames - offset, Policy.packet_frames);
        p.silent = silent or data == null;
        if (!p.silent) {
            const size = p.frames * stride;
            @memcpy(p.bytes[0..size], data.?[offset * stride ..][0..size]);
        }
        offset += p.frames;
    }
    return @intCast(needed);
}

fn publish(count: u32, padding_after: ?u32) void {
    const first = published.load(.monotonic);
    const end = first + count;
    const at = timestamp();
    var queued = padding_after;
    var index = end;
    while (index > first) {
        index -= 1;
        const packet = &packets[index % packets.len];
        packet.queued = queued;
        packet.submitted = at;
        if (queued) |n| queued = n -| packet.frames;
    }
    published.store(end, .release);
    if (waiting_for_audio.swap(false, .acq_rel)) _ = k32.SetEvent(wake_copy);
}

fn frameOf(data: ?[*]const u8, index: usize, remix: *const pcm.Remix) [pcm.max_channels]f32 {
    const bytes = data orelse return std.mem.zeroes([pcm.max_channels]f32);
    return remix.frame(game.kind, bytes, index);
}

fn outputsFor(frames: u32, step: f64) u32 {
    if (@as(f64, @floatFromInt(frames)) <= position) return 0;
    return @intFromFloat(@ceil((@as(f64, @floatFromInt(frames)) - position) / step));
}

fn write(c: *const Copy, first: u64, end: u64, frames: u32) void {
    var padding: u32 = 0;
    var hr = c.client.GetCurrentPadding(&padding);
    if (hr.failed) return stopCopy(hr);
    if (padding == 0 and c.target > 0) {
        var fill: ?*u8 = null;
        hr = c.render.GetBuffer(c.target, &fill);
        if (hr.failed) return stopCopy(hr);
        hr = c.render.ReleaseBuffer(c.target, @intCast(@intFromEnum(audio.AUDCLNT_BUFFERFLAGS_SILENT)));
        if (hr.failed) return stopCopy(hr);
        padding = c.target;
        _ = refills.fetchAdd(1, .monotonic);
    }
    const step = resample_step;
    const wanted = outputsFor(frames, step);
    const fit = @min(wanted, c.buffer - padding);
    if (fit < wanted) _ = dropped.fetchAdd(wanted - fit, .monotonic);
    var dst: ?[*]u8 = null;
    if (fit > 0) {
        var out: ?*u8 = null;
        hr = c.render.GetBuffer(fit, &out);
        if (hr.failed) return stopCopy(hr);
        dst = if (out) |o| @ptrCast(o) else return stopCopy(w32.foundation.E_FAIL);
    }
    var produced: u32 = 0;
    var index = first;
    while (index < end) : (index += 1) {
        const packet = &packets[index % packets.len];
        const source: ?[*]const u8 = if (packet.silent) null else &packet.bytes;
        for (0..packet.frames) |i| {
            window[0] = window[1];
            window[1] = window[2];
            window[2] = window[3];
            window[3] = frameOf(source, i, &c.remix);
            while (position < 1) : (position += step) {
                if (produced < fit) {
                    const t: f32 = @floatCast(position);
                    const base = @as(usize, produced) * c.out.channels;
                    for (0..c.out.channels) |ch| {
                        _ = pcm.write(c.out.kind, dst.?, base + ch, pcm.hermite(window[0][ch], window[1][ch], window[2][ch], window[3][ch], t));
                    }
                }
                produced += 1;
            }
            position -= 1;
        }
    }
    if (fit > 0) {
        if (produced < fit) @memset(dst.?[produced * pcm.blockBytes(c.out) .. fit * pcm.blockBytes(c.out)], 0);
        hr = c.render.ReleaseBuffer(fit, 0);
        if (hr.failed) return stopCopy(hr);
    }
    const packet = &packets[(end - 1) % packets.len];
    const queued = packet.queued orelse return;
    const elapsed = @as(f64, @floatFromInt(timestamp() - packet.submitted)) / @as(f64, @floatFromInt(counter_rate));
    const outstanding = @max(0, @as(f64, @floatFromInt(queued)) - elapsed * @as(f64, @floatFromInt(game.rate)));
    const lead: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(padding + fit)) - outstanding * c.cable_per_game));
    lead_window.sum += lead;
    lead_window.count += 1;
    lead_window.minimum = @min(lead_window.minimum, lead);
}

fn release(data: ?[*]u8, frames: u32, silent: bool) hooks.Release {
    if (!default.isEngaged()) return .{};
    const count = stage(data, frames, silent);
    return .{ .mixed = mix.add(data, frames, game, silent), .packets = count };
}

fn steer(c: *const Copy) void {
    var steering: Steering = .{};
    const base = 1 / c.cable_per_game;
    var goal = c.target;
    var measured_ms: u32 = 0;
    var worst_dip: u32 = 0;
    const reduction_step = std.math.divCeil(u32, c.period * Policy.steering_interval_ms, Policy.copy_settle_seconds * ms_per_second) catch unreachable;
    const interval = @divTrunc(counter_rate * Policy.steering_interval_ms, ms_per_second);
    var last = timestamp();
    var next: u64 = 0;
    const batch_frames: u32 = @max(1, @as(u32, @intFromFloat(@ceil(@as(f64, @floatFromInt(c.period)) * base))));
    while (copying.load(.acquire)) {
        const end = published.load(.acquire);
        if (next == end) {
            _ = waiting_for_audio.swap(true, .acq_rel);
            if (next == published.load(.acquire) and copying.load(.acquire)) {
                const wait = k32.WaitForSingleObject(wake_copy, Policy.steering_interval_ms);
                if (wait == w32.foundation.WAIT_FAILED) return stopCopy(w32.foundation.E_FAIL);
            }
            waiting_for_audio.store(false, .release);
            continue;
        }
        const first = next;
        var frames: u32 = 0;
        while (next < end) {
            const size = packets[next % packets.len].frames;
            if (frames != 0 and frames + size > batch_frames) break;
            frames += size;
            next += 1;
        }
        write(c, first, next, frames);
        consumed.store(next, .release);
        const at = timestamp();
        if (at - last < interval) continue;
        last = at;
        const samples = lead_window;
        lead_window = .{};
        if (samples.count == 0) continue;
        const lead = @as(f64, @floatFromInt(samples.sum)) / @as(f64, @floatFromInt(samples.count));
        last_lead.store(@intFromFloat(@round(lead)), .release);
        const dip = @max(0, @as(i64, goal) - samples.minimum);
        worst_dip = @max(worst_dip, @as(u32, @intCast(dip)));
        if (measured_ms < Policy.copy_settle_seconds * ms_per_second) measured_ms += Policy.steering_interval_ms;
        if (measured_ms >= Policy.copy_settle_seconds * ms_per_second and c.period > 0) {
            const needed = if (refills.load(.acquire) > 1 or dropped.load(.acquire) != 0) c.target else @min(c.target, c.period +| worst_dip);
            goal = @max(goal -| reduction_step, needed);
            copy_goal.store(goal, .release);
        }
        const result = steering.correct(lead - @as(f64, @floatFromInt(goal)), @floatFromInt(c.out.rate));
        resample_step = base * (1 + result.ratio);
        correction.store(ppmHundredths(result.ratio), .release);
        if (result.limited) limited.store(true, .release);
    }
}

pub fn state(out: *State) void {
    const chosen = choice;
    out.* = .{
        .status = currentStatus(),
        .hr = status_hr.load(.acquire),
        .build = build,
        .cri = if (chosen) |v| v.cri else game,
        .device = if (chosen) |v| v.device else game,
        .cable_rate = cable_rate.load(.acquire),
        .switch_fail = switch_fail,
        .stayed = @intCast(stayed_count),
        .engaged = @intFromBool(default.isEngaged()),
        .event = default.lastEvent(),
        .target_changes = default.targetChanges(),
        .copying = @intFromBool(copying.load(.acquire)),
        .copy_lost_hr = copy_lost_hr.load(.acquire),
        .copy_lead = last_lead.load(.acquire),
        .copy_target = copy_goal.load(.acquire),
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
