const std = @import("std");
const w32 = @import("win32");

const player = @import("../player.zig");
const minhook = @import("../minhook.zig");
const semaphore = @import("../job_signal/semaphore.zig");
const job = @import("../job_workers.zig");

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

const Kernel = struct {
    pub fn tryRelease(_: *const @This(), handle: semaphore.HANDLE, count: i32) bool {
        return k32.ReleaseSemaphore(handle, count, null) != 0;
    }
};

fn claim() bool {
    var n = claimed.load(.monotonic);
    while (n < surplus.load(.monotonic)) {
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
    if (@returnAddress() == wait_return and sem == @as(*anyopaque, @ptrCast(&queue.idle.handle)) and claim())
        return park(sem);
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

pub fn start(shrink: bool, counts: *job.Counts) i32 {
    if (started.swap(true, .acq_rel)) return job.ERR_ALREADY;
    const image = player.current() catch return job.ERR_PLAYER;
    const targets = image.resolveJobWorkers() catch return job.ERR_PROLOGUE;
    const slot: *const ?*Queue = @ptrCast(@alignCast(image.address(targets.queue_slot)));
    queue = @atomicLoad(?*Queue, slot, .acquire) orelse return job.ERR_QUEUE;
    full_count = queue.thread_count;
    full_maximum = queue.idle.maximum;
    if (full_maximum != full_count) return job.ERR_QUEUE;
    counts.* = .{ .started = full_count, .active = full_count };
    if (!shrink or full_count <= job.active_workers) return job.ERR_OK;
    wait_return = @intFromPtr(image.address(targets.wait_return));
    const status = install(image, targets);
    if (status != job.ERR_OK) return status;
    @atomicStore(u64, &queue.idle.maximum, job.active_workers, .release);
    @atomicStore(u32, &queue.thread_count, job.active_workers, .release);
    surplus.store(full_count - job.active_workers, .release);
    counts.active = job.active_workers;
    return job.ERR_OK;
}
