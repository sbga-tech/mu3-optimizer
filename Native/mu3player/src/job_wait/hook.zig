const std = @import("std");
const w32 = @import("win32");

const player = @import("../player.zig");
const minhook = @import("../minhook.zig");
const win32 = @import("../gpu_wait/win32.zig");
const job = @import("../job_wait.zig");

const AtomicStack = extern struct { top: ?*anyopaque, tag: u64 };
const AtomicList = extern struct { head: ?*anyopaque, tag: u64 };
const JobQueue = extern struct { stack: *AtomicStack };
const JobGroupId = extern struct { list: *AtomicList, tag: u32 };

const SignalOnFinishFn = *const fn (*JobQueue, *const JobGroupId, *anyopaque) callconv(.c) i32;

var started: std.atomic.Value(bool) = .init(false);
var original: ?SignalOnFinishFn = null;
var spin_ticks: u64 = 0;

fn hookedSignalOnFinish(queue: *JobQueue, id: *const JobGroupId, semaphore: *anyopaque) callconv(.c) i32 {
    const running: u64 = id.tag -% 1;
    const deadline = win32.qpc() +| spin_ticks;
    while (true) {
        if (@atomicLoad(u64, &id.list.tag, .acquire) != running) return 0;
        if (@atomicLoad(?*anyopaque, &queue.stack.top, .monotonic) != null) return 0;
        std.atomic.spinLoopHint();
        if (win32.qpc() >= deadline) break;
    }
    return original.?(queue, id, semaphore);
}

fn usableProcessors() u32 {
    var process: usize = 0;
    var system: usize = 0;
    if (w32.kernel32.GetProcessAffinityMask(w32.kernel32.GetCurrentProcess(), &process, &system) == 0) return 0;
    return @popCount(process);
}

fn initInner() i32 {
    if (usableProcessors() < job.min_processors) return job.ERR_FEW_PROCESSORS;
    const image = player.current() catch return job.ERR_PLAYER;
    const targets = image.resolveJobWait() catch return job.ERR_PROLOGUE;
    spin_ticks = win32.qpf() * job.spin_microseconds / std.time.us_per_s;
    minhook.initialize() catch return job.ERR_MINHOOK;

    const target = image.address(targets.signal_on_finish);
    minhook.create(target, &hookedSignalOnFinish, &original) catch return job.ERR_HOOK;
    minhook.enable(target) catch {
        minhook.remove(target) catch {};
        return job.ERR_HOOK;
    };
    return job.ERR_OK;
}

pub fn init() i32 {
    if (started.swap(true, .acq_rel)) return job.ERR_ALREADY;
    return initInner();
}
