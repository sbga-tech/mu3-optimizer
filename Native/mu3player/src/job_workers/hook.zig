const std = @import("std");
const w32 = @import("win32");

const player = @import("../player.zig");
const minhook = @import("../minhook.zig");
const semaphore = @import("../job_signal/semaphore.zig");
const job = @import("../job_workers.zig");
const affinity = @import("affinity.zig");

const k32 = w32.kernel32;
const HANDLE = w32.foundation.HANDLE;

const Queue = extern struct {
    stack: ?*anyopaque,
    queue: ?*anyopaque,
    any_group: [2]u64,
    thread_count: u32,
    pad: u32,
    threads: ?*anyopaque,
    idle: semaphore.CappedSemaphore,
    pending: i32,
    active: i32,
    quit: i32,
};

comptime {
    if (@offsetOf(Queue, "thread_count") != 0x20 or @offsetOf(Queue, "threads") != 0x28 or
        @offsetOf(Queue, "idle") != 0x30 or @offsetOf(Queue, "pending") != 0x48 or
        @offsetOf(Queue, "quit") != 0x50) @compileError("JobQueue layout");
}

const WaitFn = *const fn (*anyopaque) callconv(.c) void;
const ShutdownFn = *const fn (*Queue, i32) callconv(.c) void;

var started: std.atomic.Value(bool) = .init(false);
var queue: *Queue = undefined;
var wait_return: usize = 0;
var original_wait: ?WaitFn = null;
var original_shutdown: ?ShutdownFn = null;
var full_count: u32 = 0;
var full_maximum: u64 = 0;
var surplus: std.atomic.Value(u32) = .init(0);
var claimed: std.atomic.Value(u32) = .init(0);
var park_event: ?HANDLE = null;

const QuerySets = *const fn (?HANDLE, ?[*]u32, u32, *u32) callconv(.winapi) i32;
const SelectSets = *const fn (?HANDLE, [*]const u32, u32) callconv(.winapi) i32;
const ReadSets = *const fn (?[*]u8, u32, *u32, ?HANDLE, u32) callconv(.winapi) i32;
extern "kernel32" fn GetThreadGroupAffinity(thread: ?HANDLE, group: *affinity.Group) callconv(.winapi) i32;

const CpuSets = struct {
    read: ReadSets,
    defaults: QuerySets,
    selected: QuerySets,
    select: SelectSets,

    fn load() ?CpuSets {
        const kernel = k32.GetModuleHandleW(std.unicode.utf8ToUtf16LeStringLiteral("kernel32.dll")) orelse return null;
        return .{
            .read = @ptrCast(k32.GetProcAddress(kernel, "GetSystemCpuSetInformation") orelse return null),
            .defaults = @ptrCast(k32.GetProcAddress(kernel, "GetProcessDefaultCpuSets") orelse return null),
            .selected = @ptrCast(k32.GetProcAddress(kernel, "GetThreadSelectedCpuSets") orelse return null),
            .select = @ptrCast(k32.GetProcAddress(kernel, "SetThreadSelectedCpuSets") orelse return null),
        };
    }

    fn layout(self: CpuSets) ?affinity.Layout {
        var group: affinity.Group = undefined;
        if (GetThreadGroupAffinity(k32.GetCurrentThread(), &group) == 0) return null;
        const process = k32.GetCurrentProcess();
        var len: u32 = 0;
        _ = self.read(null, 0, &len, process, 0);
        if (len == 0) return null;
        const data = std.heap.c_allocator.alloc(u8, len) catch return null;
        defer std.heap.c_allocator.free(data);
        if (self.read(data.ptr, len, &len, process, 0) == 0) return null;
        return affinity.Layout.read(data[0..len], group) catch null;
    }

    fn place(self: CpuSets) void {
        const thread = k32.GetCurrentThread();
        var count: u32 = 0;
        if (self.defaults(k32.GetCurrentProcess(), null, 0, &count) == 0 or count != 0) return;
        if (self.selected(thread, null, 0, &count) == 0 or count != 0) return;
        const topology = self.layout() orelse return;
        var ids: [64]u32 = undefined;
        const n = topology.select(&ids, job.active_workers + 1);
        if (n != 0) _ = self.select(thread, &ids, @intCast(n));
    }
};

var cpu_sets: CpuSets = undefined;
var worker_ids: [job.active_workers]std.atomic.Value(u32) = @splat(.init(0));
var placed: std.atomic.Value(u32) = .init(0);

fn placeWorker() void {
    if (placed.load(.monotonic) == job.active_workers) return;
    const id = k32.GetCurrentThreadId();
    for (&worker_ids) |*slot| {
        if (slot.cmpxchgStrong(0, id, .monotonic, .monotonic)) |owner| {
            if (owner == id) return;
            continue;
        }
        cpu_sets.place();
        _ = placed.fetchAdd(1, .monotonic);
        return;
    }
}

const Kernel = struct {
    pub fn tryRelease(_: *const @This(), handle: semaphore.HANDLE, count: i32) bool {
        return k32.ReleaseSemaphore(handle, count, null) != 0;
    }
};

fn claim(limit: u32) bool {
    var n = claimed.load(.monotonic);
    while (n < limit) {
        n = claimed.cmpxchgWeak(n, n + 1, .acq_rel, .monotonic) orelse return true;
    }
    return false;
}

fn withdraw() bool {
    const current = &queue.idle.current;
    var v = @atomicLoad(i32, current, .monotonic);
    while (v < 0) {
        v = @cmpxchgWeak(i32, current, v, v + 1, .seq_cst, .monotonic) orelse return true;
    }
    return false;
}

fn forward() void {
    const wake = semaphore.commit(&queue.idle.current, @atomicLoad(u64, &queue.idle.maximum, .monotonic), 1);
    if (wake != 0) semaphore.release(queue.idle.handle, wake, &Kernel{});
}

fn park(sem: *anyopaque) void {
    if (!withdraw()) {
        original_wait.?(sem);
        forward();
    }
    _ = k32.WaitForSingleObject(park_event, std.math.maxInt(u32));
}

fn hookedWait(sem: *anyopaque) callconv(.c) void {
    if (@returnAddress() == wait_return and sem == @as(*anyopaque, @ptrCast(&queue.idle.handle))) {
        const limit = surplus.load(.acquire);
        if (claim(limit)) return park(sem);
        if (limit != 0) placeWorker();
    }
    original_wait.?(sem);
}

fn hookedShutdown(q: *Queue, mode: i32) callconv(.c) void {
    if (q == queue) {
        surplus.store(0, .release);
        @atomicStore(u64, &queue.idle.maximum, full_maximum, .release);
        @atomicStore(u32, &queue.thread_count, full_count, .release);
        _ = k32.SetEvent(park_event);
    }
    original_shutdown.?(q, mode);
}

fn install(image: player.Image, targets: player.JobWorkersTargets) i32 {
    park_event = k32.CreateEventW(null, 1, 0, null) orelse return job.ERR_EVENT;
    minhook.initialize() catch return job.ERR_MINHOOK;
    var hooks: minhook.HookSet = .{};
    hooks.add(image.address(targets.wait), &hookedWait, &original_wait) catch return job.ERR_HOOK;
    hooks.add(image.address(targets.shutdown), &hookedShutdown, &original_shutdown) catch {
        hooks.rollbackFrom(0);
        return job.ERR_HOOK;
    };
    hooks.enableFrom(0) catch {
        hooks.rollbackFrom(0);
        return job.ERR_HOOK;
    };
    return job.ERR_OK;
}

pub fn start(counts: *job.Counts) i32 {
    if (started.swap(true, .acq_rel)) return job.ERR_ALREADY;
    const image = player.current() catch return job.ERR_PLAYER;
    const targets = image.resolveJobWorkers() catch return job.ERR_PROLOGUE;
    const slot: *const ?*Queue = @ptrCast(@alignCast(image.address(targets.queue_slot)));
    queue = @atomicLoad(?*Queue, slot, .acquire) orelse return job.ERR_QUEUE;
    full_count = queue.thread_count;
    full_maximum = queue.idle.maximum;
    if (full_maximum != full_count) return job.ERR_QUEUE;
    counts.* = .{ .started = full_count, .active = full_count };
    if (full_count <= job.active_workers) return job.ERR_OK;
    cpu_sets = CpuSets.load() orelse return job.ERR_UNSUPPORTED;
    const topology = cpu_sets.layout() orelse return job.ERR_LAYOUT;
    if (topology.logical <= job.active_workers) return job.ERR_OK;
    var defaults: u32 = 0;
    if (cpu_sets.defaults(k32.GetCurrentProcess(), null, 0, &defaults) == 0 and defaults <= job.active_workers) return job.ERR_OK;
    wait_return = @intFromPtr(image.address(targets.wait_return));
    const status = install(image, targets);
    if (status != job.ERR_OK) return status;
    @atomicStore(u64, &queue.idle.maximum, job.active_workers, .release);
    @atomicStore(u32, &queue.thread_count, job.active_workers, .release);
    surplus.store(full_count - job.active_workers, .release);
    counts.active = job.active_workers;
    return job.ERR_OK;
}
