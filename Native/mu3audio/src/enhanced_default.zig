const std = @import("std");
const w32 = @import("win32");
const hooks = @import("wasapi_hooks.zig");

const audio = w32.media.audio;
const endpoints = w32.media.audio.endpoints;
const com = w32.system.com;
const ole32 = w32.ole32;
const k32 = w32.kernel32;
const foundation = w32.foundation;
const threading = w32.system.threading;
const console = w32.system.console;
const HRESULT = w32.zig.HRESULT;
const Guid = w32.zig.Guid;

const Policy = struct {
    const others_leave_ms = 1000;
    const others_poll_ms = 100;
    const change_settle_ms = 100;
};

pub const max_text = 4096;
const roles = [_]audio.ERole{ .eConsole, .eMultimedia, .eCommunications };
const device_active = 1;
const clsid_policy_config = Guid.initString("870af99c-171d-4f9e-af0d-e63df40c2bc9");
const iid_policy_config = Guid.initString("f8679f50-850a-41cf-9c72-430f290290c8");
const unused_policy_methods = 10;

pub const Fail = enum(u32) {
    none = 0,
    interface_missing = 1,
    set_failed = 2,
    read_back = 3,
};

pub const Event = enum(u32) {
    none = 0,
    target_changed = 1,
    cable_chosen = 2,
    unusable_chosen = 3,
    target_lost = 4,
    switch_failed = 5,
};

const PolicyConfig = extern struct {
    vtable: *const VTable,
    const VTable = extern struct {
        query: *const anyopaque,
        add_ref: *const anyopaque,
        release: *const fn (*PolicyConfig) callconv(.winapi) u32,
        unused: [unused_policy_methods]*const anyopaque,
        set_default: *const fn (*PolicyConfig, [*:0]const u16, audio.ERole) callconv(.winapi) HRESULT,
    };
};

pub const Usable = *const fn (enumerator: *audio.IMMDeviceEnumerator, device: *audio.IMMDevice) bool;
pub const IsCable = *const fn (device: *audio.IMMDevice) bool;

var policy: ?*PolicyConfig = null;
var target_id: [max_text:0]u16 = .{0} ** max_text;
var cable_id: [max_text:0]u16 = .{0} ** max_text;
var changed: [roles.len]bool = .{false} ** roles.len;
var engaged: std.atomic.Value(bool) = .init(false);
var bailed: std.atomic.Value(bool) = .init(false);
var last_event: std.atomic.Value(u32) = .init(@intFromEnum(Event.none));
var target_changes: std.atomic.Value(u32) = .init(0);
var listed_check: ?Usable = null;
var usable_check: ?Usable = null;
var cable_check: ?IsCable = null;

var cri_client: ?*audio.IMMNotificationClient = null;
var pending_id: [max_text:0]u16 = .{0} ** max_text;
var pending_lost = false;
var pending_lock: threading.RTL_SRWLOCK = .{ .Ptr = null };
var wake: ?foundation.HANDLE = null;
var worker_started = false;
var cri_device: [max_text:0]u16 = .{0} ** max_text;
var cri_device_lock: threading.RTL_SRWLOCK = .{ .Ptr = null };

fn equal(a: [*:0]const u16, b: [*:0]const u16) bool {
    return std.mem.eql(u16, std.mem.span(a), std.mem.span(b));
}

fn copyId(out: *[max_text:0]u16, id: [*:0]const u16) bool {
    const span = std.mem.span(id);
    if (span.len >= max_text) return false;
    @memcpy(out[0..span.len], span);
    out[span.len] = 0;
    return true;
}

fn defaultId(enumerator: *audio.IMMDeviceEnumerator, role: audio.ERole, out: *[max_text:0]u16) bool {
    var endpoint: ?*audio.IMMDevice = null;
    if (enumerator.GetDefaultAudioEndpoint(.eRender, role, &endpoint).failed) return false;
    const device = endpoint orelse return false;
    defer _ = device.IUnknown.Release();
    var id: ?[*:0]u16 = null;
    if (device.GetId(&id).failed) return false;
    const text = id orelse return false;
    defer ole32.CoTaskMemFree(text);
    return copyId(out, text);
}

pub fn openPolicy() bool {
    if (policy != null) return true;
    var raw: *anyopaque = undefined;
    if (ole32.CoCreateInstance(&clsid_policy_config, null, com.CLSCTX_ALL, &iid_policy_config, &raw).failed) return false;
    policy = @ptrCast(@alignCast(raw));
    return true;
}

fn setRoles(enumerator: *audio.IMMDeviceEnumerator, to: [*:0]const u16, which: [roles.len]bool) Fail {
    const p = policy orelse return .interface_missing;
    for (roles, which) |role, on| {
        if (!on) continue;
        if (p.vtable.set_default(p, to, role).failed) return .set_failed;
        var now: [max_text:0]u16 = undefined;
        if (!defaultId(enumerator, role, &now) or !equal(&now, to)) return .read_back;
    }
    return .none;
}

pub fn engage(enumerator: *audio.IMMDeviceEnumerator, target: [*:0]const u16, cable: [*:0]const u16, listed: Usable, usable: Usable, is_cable: IsCable) Fail {
    if (!openPolicy()) return .interface_missing;
    if (!copyId(&target_id, target) or !copyId(&cable_id, cable)) return .read_back;
    listed_check = listed;
    usable_check = usable;
    cable_check = is_cable;
    var communications: [max_text:0]u16 = undefined;
    changed = .{ true, true, defaultId(enumerator, .eCommunications, &communications) and equal(&communications, target) };
    engaged.store(true, .release);
    const fail = setRoles(enumerator, &cable_id, changed);
    if (fail != .none) {
        restore(enumerator);
        changed = .{false} ** roles.len;
        engaged.store(false, .release);
        return fail;
    }
    _ = k32.SetConsoleCtrlHandler(consoleEnding, 1);
    return .none;
}

pub fn restore(enumerator: *audio.IMMDeviceEnumerator) void {
    const p = policy orelse return;
    for (roles, changed) |role, on| {
        if (!on) continue;
        var now: [max_text:0]u16 = undefined;
        if (defaultId(enumerator, role, &now) and !equal(&now, &cable_id)) continue;
        _ = p.vtable.set_default(p, &target_id, role);
    }
}

fn restoreNow() void {
    if (!engaged.load(.acquire)) return;
    const init = ole32.CoInitializeEx(null, com.COINIT_MULTITHREADED);
    defer if (!init.failed) ole32.CoUninitialize();
    var raw: *anyopaque = undefined;
    if (ole32.CoCreateInstance(audio.CLSID_MMDeviceEnumerator, null, com.CLSCTX_ALL, audio.IID_IMMDeviceEnumerator, &raw).failed) return;
    const enumerator: *audio.IMMDeviceEnumerator = @ptrCast(@alignCast(raw));
    defer _ = enumerator.IUnknown.Release();
    restore(enumerator);
}

pub fn isEngaged() bool {
    return engaged.load(.acquire) and !bailed.load(.acquire);
}

pub fn bail(event: Event) void {
    if (bailed.swap(true, .acq_rel)) return;
    last_event.store(@intFromEnum(event), .release);
    stopFollowing();
}

pub fn leave() void {
    bailed.store(true, .release);
    stopFollowing();
}

fn consoleEnding(kind: u32) callconv(.winapi) i32 {
    switch (kind) {
        console.CTRL_CLOSE_EVENT, console.CTRL_LOGOFF_EVENT, console.CTRL_SHUTDOWN_EVENT => leave(),
        else => {},
    }
    return 0;
}

fn stopFollowing() void {
    k32.AcquireSRWLockExclusive(&cri_device_lock);
    cri_device = target_id;
    k32.ReleaseSRWLockExclusive(&cri_device_lock);
    restoreNow();
}

fn movesCri(role: audio.ERole, device: [*:0]const u16) bool {
    k32.AcquireSRWLockExclusive(&cri_device_lock);
    defer k32.ReleaseSRWLockExclusive(&cri_device_lock);
    if (equal(device, &cri_device)) return false;
    if (role == .eMultimedia) _ = copyId(&cri_device, device);
    return true;
}

pub fn targetId() [*:0]const u16 {
    return &target_id;
}

pub fn lastEvent() Event {
    return @enumFromInt(last_event.load(.acquire));
}

pub fn targetChanges() u32 {
    return target_changes.load(.acquire);
}

pub fn targetActive(enumerator: *audio.IMMDeviceEnumerator) bool {
    var endpoint: ?*audio.IMMDevice = null;
    if (enumerator.GetDevice(&target_id, &endpoint).failed) return false;
    const device = endpoint orelse return false;
    defer _ = device.IUnknown.Release();
    var state: u32 = 0;
    return !device.GetState(&state).failed and state == device_active;
}

fn sounding(control: *audio.IAudioSessionControl) bool {
    var state: audio.AudioSessionState = .Inactive;
    if (control.GetState(&state).failed or state != .Active) return false;
    var raw: *anyopaque = undefined;
    if (control.IUnknown.QueryInterface(endpoints.IID_IAudioMeterInformation, &raw).failed) return false;
    const meter: *endpoints.IAudioMeterInformation = @ptrCast(@alignCast(raw));
    defer _ = meter.IUnknown.Release();
    var peak: f32 = 0;
    return !meter.GetPeakValue(&peak).failed and peak > 0;
}

pub fn othersOn(enumerator: *audio.IMMDeviceEnumerator, device_id: [*:0]const u16, only_playing: bool, pids: []u32) usize {
    var endpoint: ?*audio.IMMDevice = null;
    if (enumerator.GetDevice(device_id, &endpoint).failed) return 0;
    const device = endpoint orelse return 0;
    defer _ = device.IUnknown.Release();
    var raw: *anyopaque = undefined;
    if (device.Activate(audio.IID_IAudioSessionManager2, com.CLSCTX_ALL, null, &raw).failed) return 0;
    const manager: *audio.IAudioSessionManager2 = @ptrCast(@alignCast(raw));
    defer _ = manager.IUnknown.Release();
    var found: ?*audio.IAudioSessionEnumerator = null;
    if (manager.GetSessionEnumerator(&found).failed) return 0;
    const sessions = found orelse return 0;
    defer _ = sessions.IUnknown.Release();
    var count: i32 = 0;
    if (sessions.GetCount(&count).failed) return 0;
    const own = k32.GetCurrentProcessId();
    var n: usize = 0;
    var i: i32 = 0;
    while (i < count and n < pids.len) : (i += 1) {
        var item: ?*audio.IAudioSessionControl = null;
        if (sessions.GetSession(i, &item).failed) continue;
        const control = item orelse continue;
        defer _ = control.IUnknown.Release();
        if (only_playing and !sounding(control)) continue;
        var second: *anyopaque = undefined;
        if (control.IUnknown.QueryInterface(audio.IID_IAudioSessionControl2, &second).failed) continue;
        const control2: *audio.IAudioSessionControl2 = @ptrCast(@alignCast(second));
        defer _ = control2.IUnknown.Release();
        var pid: u32 = 0;
        const hr = control2.GetProcessId(&pid);
        if (hr.failed or @as(i32, @bitCast(hr)) != 0 or pid == 0 or pid == own) continue;
        if (std.mem.indexOfScalar(u32, pids[0..n], pid) != null) continue;
        pids[n] = pid;
        n += 1;
    }
    return n;
}

pub fn waitOthersLeave(enumerator: *audio.IMMDeviceEnumerator, device_id: [*:0]const u16, stayed: []u32) usize {
    var waited: u32 = 0;
    while (true) {
        const n = othersOn(enumerator, device_id, true, stayed);
        if (n == 0 or waited >= Policy.others_leave_ms) return n;
        k32.Sleep(Policy.others_poll_ms);
        waited += Policy.others_poll_ms;
    }
}

pub fn defaultEndpoint(enumerator: *const audio.IMMDeviceEnumerator, out: ?*?*audio.IMMDevice) ?HRESULT {
    if (!isEngaged()) return null;
    return enumerator.vtable.GetDevice(enumerator, &target_id, out);
}

pub fn requestReopen() void {
    const client = cri_client orelse return;
    _ = client.vtable.OnDefaultDeviceChanged(client, .eRender, .eMultimedia, &target_id);
}

fn wrapperQuery(self: *const com.IUnknown, iid: *const Guid, out: **anyopaque) callconv(.winapi) HRESULT {
    const same = std.mem.eql(u8, std.mem.asBytes(iid), std.mem.asBytes(com.IID_IUnknown)) or
        std.mem.eql(u8, std.mem.asBytes(iid), std.mem.asBytes(audio.IID_IMMNotificationClient));
    if (!same) return foundation.E_NOINTERFACE;
    out.* = @constCast(self);
    return HRESULT.fromInt(0);
}

fn wrapperCount(_: *const com.IUnknown) callconv(.winapi) u32 {
    return 1;
}

fn onState(_: *const audio.IMMNotificationClient, id: ?[*:0]const u16, state: u32) callconv(.winapi) HRESULT {
    if (id) |device| {
        if (isEngaged() and state != device_active and equal(device, &target_id)) signal(null, true);
    }
    const c = cri_client orelse return HRESULT.fromInt(0);
    return c.vtable.OnDeviceStateChanged(c, id, state);
}

fn onAdded(_: *const audio.IMMNotificationClient, id: ?[*:0]const u16) callconv(.winapi) HRESULT {
    const c = cri_client orelse return HRESULT.fromInt(0);
    return c.vtable.OnDeviceAdded(c, id);
}

fn onRemoved(_: *const audio.IMMNotificationClient, id: ?[*:0]const u16) callconv(.winapi) HRESULT {
    if (id) |device| {
        if (isEngaged() and equal(device, &target_id)) signal(null, true);
    }
    const c = cri_client orelse return HRESULT.fromInt(0);
    return c.vtable.OnDeviceRemoved(c, id);
}

fn onDefault(_: *const audio.IMMNotificationClient, flow: audio.EDataFlow, role: audio.ERole, id: ?[*:0]const u16) callconv(.winapi) HRESULT {
    if (isEngaged()) {
        if (flow == .eRender and role == .eConsole) {
            if (id) |device| signal(device, false);
        }
        if (flow == .eRender) return HRESULT.fromInt(0);
    }
    if (flow == .eRender and bailed.load(.acquire)) {
        if (id) |device| if (!movesCri(role, device)) return HRESULT.fromInt(0);
    }
    const c = cri_client orelse return HRESULT.fromInt(0);
    return c.vtable.OnDefaultDeviceChanged(c, flow, role, id);
}

fn onProperty(_: *const audio.IMMNotificationClient, id: ?[*:0]const u16, key: w32.ui.shell.properties_system.PROPERTYKEY) callconv(.winapi) HRESULT {
    const c = cri_client orelse return HRESULT.fromInt(0);
    return c.vtable.OnPropertyValueChanged(c, id, key);
}

const wrapper_vtable: audio.IMMNotificationClient.VTable = .{
    .base = .{ .QueryInterface = wrapperQuery, .AddRef = wrapperCount, .Release = wrapperCount },
    .OnDeviceStateChanged = onState,
    .OnDeviceAdded = onAdded,
    .OnDeviceRemoved = onRemoved,
    .OnDefaultDeviceChanged = onDefault,
    .OnPropertyValueChanged = onProperty,
};
var wrapper: audio.IMMNotificationClient = .{ .vtable = &wrapper_vtable };

pub fn notificationClient(client: ?*audio.IMMNotificationClient) ?*audio.IMMNotificationClient {
    const c = client orelse return client;
    if (cri_client == null or cri_client == c) {
        cri_client = c;
        startWorker();
        return &wrapper;
    }
    return c;
}

fn signal(id: ?[*:0]const u16, lost: bool) void {
    k32.AcquireSRWLockExclusive(&pending_lock);
    if (id) |device| _ = copyId(&pending_id, device);
    if (lost) pending_lost = true;
    k32.ReleaseSRWLockExclusive(&pending_lock);
    if (wake) |w| _ = k32.SetEvent(w);
}

fn startWorker() void {
    if (worker_started) return;
    worker_started = true;
    wake = k32.CreateEventW(null, 0, 0, null);
    const thread = std.Thread.spawn(.{}, work, .{}) catch return;
    thread.detach();
}

fn work() void {
    const init = ole32.CoInitializeEx(null, com.COINIT_MULTITHREADED);
    defer if (!init.failed) ole32.CoUninitialize();
    var raw: *anyopaque = undefined;
    if (ole32.CoCreateInstance(audio.CLSID_MMDeviceEnumerator, null, com.CLSCTX_ALL, audio.IID_IMMDeviceEnumerator, &raw).failed) return;
    const enumerator: *audio.IMMDeviceEnumerator = @ptrCast(@alignCast(raw));
    while (true) {
        _ = k32.WaitForSingleObject(wake, std.math.maxInt(u32));
        while (k32.WaitForSingleObject(wake, Policy.change_settle_ms) == foundation.WAIT_OBJECT_0) {}
        if (!isEngaged()) continue;
        var id: [max_text:0]u16 = undefined;
        k32.AcquireSRWLockExclusive(&pending_lock);
        id = pending_id;
        pending_id[0] = 0;
        const lost = pending_lost;
        pending_lost = false;
        k32.ReleaseSRWLockExclusive(&pending_lock);
        if (lost) {
            bail(.target_lost);
            continue;
        }
        if (id[0] == 0 or equal(&id, &cable_id)) continue;
        if (equal(&id, &target_id)) {
            keepCable(enumerator);
            continue;
        }
        choose(enumerator, &id);
    }
}

fn keepCable(enumerator: *audio.IMMDeviceEnumerator) void {
    if (setRoles(enumerator, &cable_id, changed) == .none) return;
    bail(.switch_failed);
    requestReopen();
}

fn choose(enumerator: *audio.IMMDeviceEnumerator, id: [*:0]const u16) void {
    var endpoint: ?*audio.IMMDevice = null;
    if (enumerator.GetDevice(id, &endpoint).failed) return;
    const device = endpoint orelse return;
    defer _ = device.IUnknown.Release();
    if (cable_check.?(device)) {
        bail(.cable_chosen);
        requestReopen();
        return;
    }
    if (!listed_check.?(enumerator, device)) {
        bail(.unusable_chosen);
        requestReopen();
        return;
    }
    if (setRoles(enumerator, &cable_id, changed) != .none) {
        bail(.switch_failed);
        requestReopen();
        return;
    }
    var stayed: [1]u32 = undefined;
    _ = waitOthersLeave(enumerator, id, &stayed);
    if (!usable_check.?(enumerator, device)) {
        bail(.unusable_chosen);
        requestReopen();
        return;
    }
    _ = copyId(&target_id, id);
    _ = target_changes.fetchAdd(1, .acq_rel);
    last_event.store(@intFromEnum(Event.target_changed), .release);
    requestReopen();
}
