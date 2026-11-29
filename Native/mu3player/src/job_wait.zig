const builtin = @import("builtin");
const status = @import("status.zig");

pub const ERR_OK: i32 = 0;
pub const ERR_UNSUPPORTED: i32 = status.JOB_WAIT | 1;
pub const ERR_ALREADY: i32 = status.JOB_WAIT | 2;
pub const ERR_PLAYER: i32 = status.JOB_WAIT | 3;
pub const ERR_PROLOGUE: i32 = status.JOB_WAIT | 4;
pub const ERR_MINHOOK: i32 = status.JOB_WAIT | 5;
pub const ERR_HOOK: i32 = status.JOB_WAIT | 6;
pub const ERR_FEW_PROCESSORS: i32 = status.JOB_WAIT | 7;

pub const spin_microseconds: u64 = 10;
pub const min_processors: u32 = 4;

const impl = if (builtin.os.tag == .windows)
    @import("job_wait/hook.zig")
else
    struct {
        fn init() i32 {
            return ERR_UNSUPPORTED;
        }
    };

pub fn init() i32 {
    return impl.init();
}
