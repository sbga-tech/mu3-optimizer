const reflex_anti_lag = @import("reflex_anti_lag.zig");
const flip_model = @import("flip_model.zig");

comptime {
    if (@sizeOf(*anyopaque) != 8) @compileError("mu3video requires 64-bit pointers");
}

export fn mu3_reflex_anti_lag_init(texture: ?*anyopaque, backend: *u32) i32 {
    return reflex_anti_lag.init(texture, backend);
}

export fn mu3_reflex_anti_lag_frame() i32 {
    return reflex_anti_lag.frame();
}

export fn mu3_reflex_anti_lag_detail() i32 {
    return reflex_anti_lag.detail();
}

export fn mu3_reflex_anti_lag_verify(sleep_interval_us: *u32) i32 {
    return reflex_anti_lag.verify(sleep_interval_us);
}

export fn mu3_flip_model_init(waitable: bool) i32 {
    return flip_model.init(waitable);
}

export fn mu3_flip_model_state() i32 {
    return flip_model.state();
}

export fn mu3_flip_model_wait_state() i32 {
    return flip_model.waitState();
}

export fn mu3_flip_model_wait() i32 {
    return flip_model.waitForFrame();
}
