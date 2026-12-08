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

const AUDIO_HOOKS: i32 = 0x00090000;
pub const ERR_OK: i32 = 0;
pub const ERR_UNSUPPORTED: i32 = AUDIO_HOOKS | 1;
pub const ERR_DEVICE: i32 = AUDIO_HOOKS | 2;
pub const ERR_ACTIVATE: i32 = AUDIO_HOOKS | 3;
pub const ERR_PROTECT: i32 = AUDIO_HOOKS | 4;

const thread_query_set_win32_start_address = 9;
const render_classes = 4;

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
    opened: *const fn (client: *const Client, exclusive: bool) void,
    padding: *const fn (client: *const Client, real: u32) u32,
    released: *const fn (client: *const Client, frames: u32) void,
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
};

pub var queue: ?QueueHooks = null;

var installed: std.atomic.Value(bool) = .init(false);
var install_status: i32 = ERR_OK;
var original_initialize: ?InitializeFn = null;
var original_padding: ?PaddingFn = null;
var original_buffer_size: ?BufferSizeFn = null;
var render_hooks: [render_classes]?RenderHooks = @splat(null);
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

pub fn realPadding(client: *const Client, padding: *u32) HRESULT {
    return original_padding.?(client, padding);
}

pub fn bufferFrames(client: *const Client, frames: *u32) HRESULT {
    return original_buffer_size.?(client, frames);
}

pub fn initializeShared(client: *const Client, open: Open) HRESULT {
    return original_initialize.?(client, .SHARED, open.flags, open.duration, open.periodicity, open.format, open.session);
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
    slot.* = .{ .table = table, .release = table.ReleaseBuffer };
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

fn opened(client: *const Client, is_exclusive: bool) void {
    exclusive_client.store(if (is_exclusive) @intFromPtr(client) else 0, .release);
    stream = client;
    hookRender(client);
    if (queue) |q| q.opened(client, is_exclusive);
}

fn hookedInitialize(
    client: *const Client,
    mode: audio.AUDCLNT_SHAREMODE,
    flags: u32,
    duration: i64,
    periodicity: i64,
    format: ?*const audio.WAVEFORMATEX,
    session: ?*const Guid,
) callconv(.winapi) HRESULT {
    if (!fromCri(@returnAddress())) return original_initialize.?(client, mode, flags, duration, periodicity, format, session);
    if (mode == .SHARED) {
        const open: Open = .{ .flags = flags, .duration = duration, .periodicity = periodicity, .format = format, .session = session };
        const hr = if (queue) |q| q.open_shared(client, open) else initializeShared(client, open);
        if (!hr.failed) opened(client, false);
        return hr;
    }
    if (queue) |q| q.exclusive_requested();
    const hr = original_initialize.?(client, mode, flags, duration, periodicity, format, session);
    if (!hr.failed) opened(client, true);
    return hr;
}

fn hookedPadding(client: *const Client, padding: ?*u32) callconv(.winapi) HRESULT {
    if (!fromCri(@returnAddress())) return original_padding.?(client, padding);
    lock();
    defer unlock();
    const hr = original_padding.?(client, padding);
    if (hr.failed) return hr;
    const out = padding orelse return hr;
    if (queue) |q| out.* = q.padding(client, out.*);
    return hr;
}

fn hookedRelease(render: *const Render, frames: u32, flags: u32) callconv(.winapi) HRESULT {
    const original_release = originals(render).release;
    if (!fromCri(@returnAddress())) return original_release(render, frames, flags);
    lock();
    defer unlock();
    const hr = original_release(render, frames, flags);
    if (hr.failed) return hr;
    if (queue) |q| {
        if (stream) |client| q.released(client, frames);
    }
    return hr;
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
    if (!protect(&table.GetCurrentPadding, &hookedPadding)) return ERR_PROTECT;
    if (!protect(&table.Initialize, &hookedInitialize)) return ERR_PROTECT;
    return ERR_OK;
}
