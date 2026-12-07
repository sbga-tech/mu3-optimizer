const low_latency = @import("low_latency.zig");
const flip_model = @import("flip_model.zig");
const audio_period = @import("audio_period.zig");
const audio_queue = @import("audio_queue.zig");
const audio_burst = @import("audio_burst.zig");

comptime {
    if (@sizeOf(*anyopaque) != 8) @compileError("mu3latency requires 64-bit pointers");
}

export fn mu3_low_latency_init(texture: ?*anyopaque, backend: *u32) i32 {
    return low_latency.init(texture, backend);
}

export fn mu3_low_latency_frame() i32 {
    return low_latency.frame();
}

export fn mu3_low_latency_detail() i32 {
    return low_latency.detail();
}

export fn mu3_low_latency_verify(sleep_interval_us: *u32) i32 {
    return low_latency.verify(sleep_interval_us);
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

export fn mu3_audio_period_start(periods: *audio_period.Periods) i32 {
    return audio_period.start(periods);
}

export fn mu3_audio_period_release() void {
    audio_period.release();
}

export fn mu3_audio_period_detail() i32 {
    return audio_period.lastDetail();
}

export fn mu3_audio_queue_start(steps_per_second: u32) i32 {
    return audio_queue.start(steps_per_second);
}

export fn mu3_audio_queue_chart(playing: u32, state: *audio_queue.State) void {
    audio_queue.chart(playing != 0, state);
}

export fn mu3_audio_queue_excess() u32 {
    return audio_queue.excess();
}

export fn mu3_audio_queue_mixing(state: *audio_burst.Mixing) void {
    audio_burst.mixing(state);
}

export fn mu3_audio_queue_bursts(out: *audio_burst.Summary) void {
    audio_burst.summary(out);
}

export fn mu3_audio_queue_handovers(out: *audio_burst.Handover) void {
    audio_burst.handovers(out);
}
