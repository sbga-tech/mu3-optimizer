const builtin = @import("builtin");
const status = @import("status.zig");

pub const ERR_OK: i32 = 0;
pub const ERR_UNSUPPORTED: i32 = status.JOB_WORKERS | 1;
pub const ERR_ALREADY: i32 = status.JOB_WORKERS | 2;
pub const ERR_PLAYER: i32 = status.JOB_WORKERS | 3;
pub const ERR_PROLOGUE: i32 = status.JOB_WORKERS | 4;
pub const ERR_MINHOOK: i32 = status.JOB_WORKERS | 5;
pub const ERR_HOOK: i32 = status.JOB_WORKERS | 6;
pub const ERR_QUEUE: i32 = status.JOB_WORKERS | 7;
pub const ERR_EVENT: i32 = status.JOB_WORKERS | 8;
pub const ERR_LAYOUT: i32 = status.JOB_WORKERS | 9;

pub const active_workers: u32 = 3;

pub const Counts = extern struct { started: u32, active: u32 };

const impl = if (builtin.os.tag == .windows)
    @import("job_workers/hook.zig")
else
    struct {
        fn start(_: *Counts) i32 {
            return ERR_UNSUPPORTED;
        }
    };

pub fn start(counts: *Counts) i32 {
    return impl.start(counts);
}
