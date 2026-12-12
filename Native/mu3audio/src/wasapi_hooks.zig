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
const Guid = w32.zig.Guid;

pub const Client = audio.IAudioClient;
pub const Render = audio.IAudioRenderClient;
pub const Enumerator = audio.IMMDeviceEnumerator;
pub const Device = audio.IMMDevice;
pub const InitializeFn = @FieldType(Client.VTable, "Initialize");
const PaddingFn = @FieldType(Client.VTable, "GetCurrentPadding");
const BufferSizeFn = @FieldType(Client.VTable, "GetBufferSize");
const ReleaseFn = @FieldType(Render.VTable, "ReleaseBuffer");
const GetBufferFn = @FieldType(Render.VTable, "GetBuffer");
const DefaultFn = @FieldType(Enumerator.VTable, "GetDefaultAudioEndpoint");
const RegisterFn = @FieldType(Enumerator.VTable, "RegisterEndpointNotificationCallback");
const UnregisterFn = @FieldType(Enumerator.VTable, "UnregisterEndpointNotificationCallback");
pub const NotificationClient = audio.IMMNotificationClient;

const AUDIO_HOOKS: i32 = 0x00090000;
pub const ERR_OK: i32 = 0;
pub const ERR_UNSUPPORTED: i32 = AUDIO_HOOKS | 1;
pub const ERR_DEVICE: i32 = AUDIO_HOOKS | 2;
pub const ERR_ACTIVATE: i32 = AUDIO_HOOKS | 3;
pub const ERR_PROTECT: i32 = AUDIO_HOOKS | 4;

const thread_query_set_win32_start_address = 9;
const render_classes = 4;
const silent_flag: u32 = @intCast(@intFromEnum(audio.AUDCLNT_BUFFERFLAGS_SILENT));

const pe = struct {
    const new_header_field = 0x3C;
    const signature_size = 4;
    const file_header_size = 20;
    const optional_size_of_image_field = 56;
    const size_of_image_field = signature_size + file_header_size + optional_size_of_image_field;
};

pub const Open = struct {
    flags: u32,
    duration: i64,
    periodicity: i64,
    format: ?*const audio.WAVEFORMATEX,
    session: ?*const Guid,
};

pub const QueueHooks = struct {
    exclusive_requested: *const fn () void,
    open_shared: *const fn (client: *const Client, open: Open) HRESULT,
    opened: *const fn (client: *const Client, exclusive: bool, rate: u32, stride: u32) void,
    padding: *const fn (client: *const Client, real: u32) u32,
    released: *const fn (client: *const Client, frames: u32, padding_after: ?u32) void,
};

pub const Outcome = union(enum) {
    opened: struct { result: HRESULT, stride: u32 },
    shared,
    pass_through,
};

pub const Release = struct { mixed: bool = false, packets: u32 = 0 };

pub const ExclusiveHooks = struct {
    open_exclusive: *const fn (client: *const Client, open: Open) Outcome,
    shared_opened: *const fn () void,
    invalidated: *const fn (client: *const Client) void,
    release: *const fn (data: ?[*]u8, frames: u32, silent: bool) Release,
    publish: *const fn (packets: u32, padding_after: ?u32) void,
    default_endpoint: *const fn (enumerator: *const Enumerator, out: ?*?*Device) ?HRESULT,
    notification_client: *const fn (client: ?*NotificationClient) ?*NotificationClient,
};

pub const FormatHooks = struct {
    shared: *const fn () void,
    buffer: *const fn (device_buffer: [*]u8) [*]u8,
    convert: *const fn (frames: u32) void,
};

extern "ntdll" fn NtQueryInformationThread(
    thread: ?foundation.HANDLE,
    class: i32,
    information: *anyopaque,
    length: u32,
    returned: ?*u32,
) callconv(.winapi) i32;

const RenderHooks = struct {
    table: *const Render.VTable,
    release: ReleaseFn,
    get_buffer: GetBufferFn,
};

pub var queue: ?QueueHooks = null;
pub var exclusive: ?ExclusiveHooks = null;
pub var format: ?FormatHooks = null;

var installed: std.atomic.Value(bool) = .init(false);
var install_status: i32 = ERR_OK;
var original_initialize: ?InitializeFn = null;
var original_padding: ?PaddingFn = null;
var original_buffer_size: ?BufferSizeFn = null;
var original_default: ?DefaultFn = null;
var original_register: ?RegisterFn = null;
var original_unregister: ?UnregisterFn = null;
var render_hooks: [render_classes]?RenderHooks = @splat(null);
var cri_data: ?[*]u8 = null;
var stream: ?*const Client = null;
var exclusive_client: std.atomic.Value(usize) = .init(0);
var cri_base: usize = 0;
var cri_end: usize = 0;
var lock_word: w32.system.threading.RTL_SRWLOCK = .{ .Ptr = null };

pub fn lock() void {
    k32.AcquireSRWLockExclusive(&lock_word);
}

pub fn unlock() void {
    k32.ReleaseSRWLockExclusive(&lock_word);
}

pub fn fromCri(address: usize) bool {
    if (cri_base == 0) {
        const module = k32.GetModuleHandleW(std.unicode.utf8ToUtf16LeStringLiteral("cri_ware_unity.dll")) orelse return false;
        const base = @intFromPtr(module);
        const nt = base + @as(*align(1) const u32, @ptrFromInt(base + pe.new_header_field)).*;
        cri_end = base + @as(*align(1) const u32, @ptrFromInt(nt + pe.size_of_image_field)).*;
        cri_base = base;
    }
    return address >= cri_base and address < cri_end;
}

pub fn threadStartedByCri() bool {
    var start_address: usize = 0;
    if (NtQueryInformationThread(k32.GetCurrentThread(), thread_query_set_win32_start_address, &start_address, @sizeOf(usize), null) < 0) return false;
    return fromCri(start_address);
}

pub fn isExclusive(client: *const Client) bool {
    return exclusive_client.load(.acquire) == @intFromPtr(client);
}

const ks = w32.media.kernel_streaming;

pub fn transferPosition(client: *const Client) ?ks.KSAUDIO_POSITIONEX {
    var raw: ?*anyopaque = null;
    if (client.GetService(ks.IID_IKsControl, @ptrCast(&raw)).failed) return null;
    const control: *const ks.IKsControl = @ptrCast(@alignCast(raw orelse return null));
    defer _ = control.IUnknown.Release();
    var property: ks.KSIDENTIFIER = .{ .Anonymous = .{ .Anonymous = .{
        .Set = Guid.initString("45ffaaa0-6e1b-11d0-bcf2-444553540000"),
        .Id = @intFromEnum(ks.KSPROPERTY_AUDIO_POSITIONEX),
        .Flags = ks.KSPROPERTY_TYPE_GET,
    } } };
    var value = std.mem.zeroes(ks.KSAUDIO_POSITIONEX);
    var bytes: u32 = 0;
    const result = control.KsProperty(&property, @sizeOf(ks.KSIDENTIFIER), &value, @sizeOf(ks.KSAUDIO_POSITIONEX), &bytes);
    if (result.failed or bytes != @sizeOf(ks.KSAUDIO_POSITIONEX)) return null;
    return value;
}

pub fn bufferFrames(client: *const Client, frames: *u32) HRESULT {
    return original_buffer_size.?(client, frames);
}

pub fn initializeExclusive(client: *const Client, mode: audio.AUDCLNT_SHAREMODE, flags: u32, duration: i64, periodicity: i64, wave: ?*const audio.WAVEFORMATEX, session: ?*const Guid) callconv(.winapi) HRESULT {
    return original_initialize.?(client, mode, flags, duration, periodicity, wave, session);
}

pub fn initializeShared(client: *const Client, open: Open) HRESULT {
    return original_initialize.?(client, .SHARED, open.flags, open.duration, open.periodicity, open.format, open.session);
}

fn queuedFrames() ?u32 {
    const client = stream orelse return null;
    var frames: u32 = 0;
    return if (original_padding.?(client, &frames).failed) null else frames;
}

fn protect(slot: anytype, value: @TypeOf(slot.*)) bool {
    var old: memory.PAGE_PROTECTION_FLAGS = undefined;
    if (k32.VirtualProtect(@ptrCast(slot), @sizeOf(@TypeOf(slot.*)), memory.PAGE_READWRITE, &old) == 0) return false;
    slot.* = value;
    _ = k32.VirtualProtect(@ptrCast(slot), @sizeOf(@TypeOf(slot.*)), old, &old);
    return true;
}

fn hookRender(client: *const Client) void {
    var raw: *anyopaque = undefined;
    if (client.GetService(audio.IID_IAudioRenderClient, &raw).failed) return;
    const render: *const Render = @ptrCast(@alignCast(raw));
    defer _ = render.IUnknown.Release();
    const table: *Render.VTable = @constCast(render.vtable);
    if (table.ReleaseBuffer == &hookedRelease) return;
    const slot = for (&render_hooks) |*slot| {
        if (slot.* == null) break slot;
    } else return;
    slot.* = .{ .table = table, .release = table.ReleaseBuffer, .get_buffer = table.GetBuffer };
    _ = protect(&table.GetBuffer, &hookedGetBuffer);
    _ = protect(&table.ReleaseBuffer, &hookedRelease);
}

fn originals(render: *const Render) RenderHooks {
    for (render_hooks) |slot| {
        if (slot) |hooks| {
            if (hooks.table == render.vtable) return hooks;
        }
    }
    unreachable;
}

fn opened(client: *const Client, is_exclusive: bool, wave: ?*const audio.WAVEFORMATEX, stride: u32) void {
    exclusive_client.store(if (is_exclusive) @intFromPtr(client) else 0, .release);
    stream = client;
    hookRender(client);
    if (queue) |q| q.opened(client, is_exclusive, if (wave) |f| f.nSamplesPerSec else 0, stride);
}

fn openShared(client: *const Client, open: Open) HRESULT {
    if (format) |f| f.shared();
    const hr = if (queue) |q| q.open_shared(client, open) else initializeShared(client, open);
    if (!hr.failed) {
        opened(client, false, open.format, 0);
        if (exclusive) |e| e.shared_opened();
    }
    return hr;
}

fn hookedInitialize(
    client: *const Client,
    mode: audio.AUDCLNT_SHAREMODE,
    flags: u32,
    duration: i64,
    periodicity: i64,
    format_arg: ?*const audio.WAVEFORMATEX,
    session: ?*const Guid,
) callconv(.winapi) HRESULT {
    if (!fromCri(@returnAddress())) return original_initialize.?(client, mode, flags, duration, periodicity, format_arg, session);
    const open: Open = .{ .flags = flags, .duration = duration, .periodicity = periodicity, .format = format_arg, .session = session };
    if (mode == .SHARED) return openShared(client, open);
    if (queue) |q| q.exclusive_requested();
    if (exclusive) |e| {
        switch (e.open_exclusive(client, open)) {
            .opened => |stream_info| {
                if (!stream_info.result.failed) opened(client, true, format_arg, stream_info.stride);
                return stream_info.result;
            },
            .shared => {
                var shared = open;
                shared.flags |= audio.AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM | audio.AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY;
                return openShared(client, shared);
            },
            .pass_through => {},
        }
    }
    if (format) |f| f.shared();
    const hr = original_initialize.?(client, mode, flags, duration, periodicity, format_arg, session);
    if (!hr.failed) opened(client, true, format_arg, if (format_arg) |f| f.nBlockAlign else 0);
    return hr;
}

fn hookedGetBuffer(render: *const Render, frames: u32, data: ?*?*u8) callconv(.winapi) HRESULT {
    const hr = originals(render).get_buffer(render, frames, data);
    if (hr.failed or !fromCri(@returnAddress())) return hr;
    const out = data orelse return hr;
    const device_buffer: [*]u8 = @ptrCast(out.* orelse return hr);
    const buffer = if (format) |f| f.buffer(device_buffer) else device_buffer;
    out.* = @ptrCast(buffer);
    cri_data = buffer;
    return hr;
}

fn hookedPadding(client: *const Client, padding: ?*u32) callconv(.winapi) HRESULT {
    if (!fromCri(@returnAddress())) return original_padding.?(client, padding);
    lock();
    defer unlock();
    const hr = original_padding.?(client, padding);
    if (hr.failed) {
        if (@as(u32, @bitCast(hr)) == @as(u32, @bitCast(audio.AUDCLNT_E_DEVICE_INVALIDATED)) and isExclusive(client)) {
            if (exclusive) |e| e.invalidated(client);
        }
        return hr;
    }
    const out = padding orelse return hr;
    if (queue) |q| out.* = q.padding(client, out.*);
    return hr;
}

fn hookedRelease(render: *const Render, frames: u32, flags: u32) callconv(.winapi) HRESULT {
    const original_release = originals(render).release;
    if (!fromCri(@returnAddress())) return original_release(render, frames, flags);
    lock();
    defer unlock();
    const staged = if (exclusive) |e| e.release(cri_data, frames, flags & silent_flag != 0) else Release{};
    const release_flags = if (staged.mixed) flags & ~silent_flag else flags;
    if (format) |f| f.convert(frames);
    const hr = original_release(render, frames, release_flags);
    if (hr.failed) return hr;
    const after = if (queue != null or staged.packets != 0) queuedFrames() else null;
    if (staged.packets != 0) exclusive.?.publish(staged.packets, after);
    if (queue) |q| {
        if (stream) |client| q.released(client, frames, after);
    }
    return hr;
}

fn hookedDefault(enumerator: *const Enumerator, flow: audio.EDataFlow, role: audio.ERole, out: ?*?*Device) callconv(.winapi) HRESULT {
    if (flow == .eRender and fromCri(@returnAddress())) {
        if (exclusive) |e| {
            if (e.default_endpoint(enumerator, out)) |hr| return hr;
        }
    }
    return original_default.?(enumerator, flow, role, out);
}

fn hookedRegister(enumerator: *const Enumerator, client: ?*NotificationClient) callconv(.winapi) HRESULT {
    if (fromCri(@returnAddress())) {
        if (exclusive) |e| return original_register.?(enumerator, e.notification_client(client));
    }
    return original_register.?(enumerator, client);
}

fn hookedUnregister(enumerator: *const Enumerator, client: ?*NotificationClient) callconv(.winapi) HRESULT {
    if (fromCri(@returnAddress())) {
        if (exclusive) |e| return original_unregister.?(enumerator, e.notification_client(client));
    }
    return original_unregister.?(enumerator, client);
}

pub fn install() i32 {
    if (builtin.os.tag != .windows) return ERR_UNSUPPORTED;
    if (installed.swap(true, .acq_rel)) return install_status;
    install_status = installHooks();
    return install_status;
}

fn installHooks() i32 {
    const init = ole32.CoInitializeEx(null, com.COINIT_MULTITHREADED);
    defer if (!init.failed) ole32.CoUninitialize();
    var raw: *anyopaque = undefined;
    if (ole32.CoCreateInstance(audio.CLSID_MMDeviceEnumerator, null, com.CLSCTX_ALL, audio.IID_IMMDeviceEnumerator, &raw).failed) return ERR_DEVICE;
    const enumerator: *Enumerator = @ptrCast(@alignCast(raw));
    defer _ = enumerator.IUnknown.Release();
    var endpoint: ?*Device = null;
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
    const enumerators: *Enumerator.VTable = @constCast(enumerator.vtable);
    original_default = enumerators.GetDefaultAudioEndpoint;
    original_register = enumerators.RegisterEndpointNotificationCallback;
    original_unregister = enumerators.UnregisterEndpointNotificationCallback;
    if (!protect(&table.GetCurrentPadding, &hookedPadding)) return ERR_PROTECT;
    if (!protect(&table.Initialize, &hookedInitialize)) return ERR_PROTECT;
    if (!protect(&enumerators.GetDefaultAudioEndpoint, &hookedDefault)) return ERR_PROTECT;
    if (!protect(&enumerators.RegisterEndpointNotificationCallback, &hookedRegister)) return ERR_PROTECT;
    if (!protect(&enumerators.UnregisterEndpointNotificationCallback, &hookedUnregister)) return ERR_PROTECT;
    return ERR_OK;
}
