const std = @import("std");
const w32 = @import("win32");

const audio = w32.media.audio;
const ks = w32.media.kernel_streaming;
const mm = w32.media.multimedia;

pub const Kind = enum(u32) {
    int16 = 0,
    int24in32 = 1,
    float32 = 2,
    int32 = 3,
    int24packed = 4,
};

pub const Format = extern struct {
    kind: Kind,
    channels: u32,
    rate: u32,
};

const extensible_extra_bytes = 22;
const front_pair_mask = 0x3;
const front_left_speaker: u32 = 0x1;
const front_right_speaker: u32 = 0x2;
const lfe_speaker: u32 = 0x8;
const left_speakers: u32 = 0x1 | 0x10 | 0x40 | 0x200 | 0x1000 | 0x8000;
const right_speakers: u32 = 0x2 | 0x20 | 0x80 | 0x400 | 0x4000 | 0x20000;
const folded_gain: f32 = std.math.sqrt1_2;
pub const max_channels = 8;
const five_one_mask = 0x3F;
const five_one_channels = 6;
const int16_scale: f32 = 32768;
const int24_scale: f32 = 8388608;
const int32_scale: f64 = 2147483648;
const int24_shift = 8;
const full_scale: f32 = 1;

pub fn hermite(a: f32, b: f32, c: f32, d: f32, t: f32) f32 {
    const c1 = 0.5 * (c - a);
    const c2 = a - 2.5 * b + 2 * c - 0.5 * d;
    const c3 = 0.5 * (d - a) + 1.5 * (b - c);
    return ((c3 * t + c2) * t + c1) * t + b;
}

pub fn containerBits(kind: Kind) u16 {
    return switch (kind) {
        .int16 => 16,
        .int24packed => 24,
        .int24in32, .float32, .int32 => 32,
    };
}

fn validBits(kind: Kind) u16 {
    return switch (kind) {
        .int16 => 16,
        .int24in32, .int24packed => 24,
        .float32, .int32 => 32,
    };
}

pub fn blockBytes(f: Format) u32 {
    return f.channels * containerBits(f.kind) / 8;
}

pub fn defaultMask(channels: u32) u32 {
    return if (channels == five_one_channels) five_one_mask else front_pair_mask;
}

pub fn waveWithMask(f: Format, mask: u32) audio.WAVEFORMATEXTENSIBLE {
    const block: u16 = @intCast(blockBytes(f));
    return .{
        .Format = .{
            .wFormatTag = @intCast(ks.WAVE_FORMAT_EXTENSIBLE),
            .nChannels = @intCast(f.channels),
            .nSamplesPerSec = f.rate,
            .nAvgBytesPerSec = f.rate * block,
            .nBlockAlign = block,
            .wBitsPerSample = containerBits(f.kind),
            .cbSize = extensible_extra_bytes,
        },
        .Samples = .{ .wValidBitsPerSample = validBits(f.kind) },
        .dwChannelMask = mask,
        .SubFormat = if (f.kind == .float32) mm.CLSID_KSDATAFORMAT_SUBTYPE_IEEE_FLOAT.* else ks.CLSID_KSDATAFORMAT_SUBTYPE_PCM.*,
    };
}

pub const Layout = struct {
    channels: u32,
    mask: u32,
};

fn fits(layout: Layout) bool {
    return layout.channels >= 1 and layout.channels <= max_channels and @popCount(layout.mask) == layout.channels;
}

fn slot(mask: u32, speaker: u32) usize {
    return @popCount(mask & (speaker - 1));
}

pub const Remix = struct {
    from: u32,
    to: u32,
    gains: [max_channels][max_channels]f32,
    surround_to_stereo: bool,

    pub fn init(from: Layout, to: Layout) ?Remix {
        if (!fits(from) or !fits(to) or to.mask & front_pair_mask != front_pair_mask) return null;
        var remix: Remix = .{
            .from = from.channels,
            .to = to.channels,
            .gains = std.mem.zeroes([max_channels][max_channels]f32),
            .surround_to_stereo = from.mask == five_one_mask and to.mask == front_pair_mask,
        };
        const left = slot(to.mask, front_left_speaker);
        const right = slot(to.mask, front_right_speaker);
        var rest = from.mask;
        var source: usize = 0;
        while (rest != 0) : (source += 1) {
            const speaker = rest & (0 -% rest);
            rest &= rest - 1;
            if (to.mask & speaker != 0) {
                remix.gains[slot(to.mask, speaker)][source] = 1;
            } else if (speaker != lfe_speaker) {
                if (speaker & right_speakers == 0) remix.gains[left][source] = folded_gain;
                if (speaker & left_speakers == 0) remix.gains[right][source] = folded_gain;
            }
        }
        return remix;
    }

    pub fn frame(self: *const Remix, kind: Kind, data: [*]const u8, index: usize) [max_channels]f32 {
        var out = std.mem.zeroes([max_channels]f32);
        const base = index * self.from;
        if (self.surround_to_stereo and kind == .int24in32) {
            const center = folded_gain * read(.int24in32, data, base + 2);
            inline for (0..2) |side| {
                out[side] = read(.int24in32, data, base + side) + center + folded_gain * read(.int24in32, data, base + 4 + side);
            }
            return out;
        }
        for (0..self.from) |source| {
            const value = read(kind, data, base + source);
            for (0..self.to) |dest| out[dest] += self.gains[dest][source] * value;
        }
        return out;
    }
};

pub fn ofMix(mix: *const audio.WAVEFORMATEX) ?Format {
    const tag: u32 = mix.wFormatTag;
    const extensible = tag == ks.WAVE_FORMAT_EXTENSIBLE;
    const sub = &@as(*const audio.WAVEFORMATEXTENSIBLE, @ptrCast(mix)).SubFormat;
    const is_float = tag == mm.WAVE_FORMAT_IEEE_FLOAT or
        (extensible and std.mem.eql(u8, std.mem.asBytes(sub), std.mem.asBytes(mm.CLSID_KSDATAFORMAT_SUBTYPE_IEEE_FLOAT)));
    const is_pcm = tag == audio.WAVE_FORMAT_PCM or
        (extensible and std.mem.eql(u8, std.mem.asBytes(sub), std.mem.asBytes(ks.CLSID_KSDATAFORMAT_SUBTYPE_PCM)));
    const container = mix.wBitsPerSample;
    const valid: u16 = if (extensible) @as(*const audio.WAVEFORMATEXTENSIBLE, @ptrCast(mix)).Samples.wValidBitsPerSample else container;
    const kind: Kind = if (is_float and container == 32)
        .float32
    else if (is_pcm and container == 16)
        .int16
    else if (is_pcm and container == 24)
        .int24packed
    else if (is_pcm and container == 32 and valid == 24)
        .int24in32
    else if (is_pcm and container == 32 and valid == 32)
        .int32
    else
        return null;
    return .{ .kind = kind, .channels = mix.nChannels, .rate = mix.nSamplesPerSec };
}

pub fn read(kind: Kind, data: [*]const u8, index: usize) f32 {
    return switch (kind) {
        .int16 => @as(f32, @floatFromInt(@as([*]align(1) const i16, @ptrCast(data))[index])) / int16_scale,
        .int24in32 => @as(f32, @floatFromInt(@as([*]align(1) const i32, @ptrCast(data))[index] >> int24_shift)) / int24_scale,
        .int32 => @floatCast(@as(f64, @floatFromInt(@as([*]align(1) const i32, @ptrCast(data))[index])) / int32_scale),
        .int24packed => blk: {
            const at = data + index * 3;
            const raw: i32 = @as(i32, at[0]) | (@as(i32, at[1]) << 8) | (@as(i32, @as(i8, @bitCast(at[2]))) << 16);
            break :blk @as(f32, @floatFromInt(raw)) / int24_scale;
        },
        .float32 => @as([*]align(1) const f32, @ptrCast(data))[index],
    };
}

pub fn write(kind: Kind, data: [*]u8, index: usize, value: f32) bool {
    const clipped = value > full_scale or value < -full_scale;
    const v = std.math.clamp(value, -full_scale, full_scale);
    switch (kind) {
        .int16 => @as([*]align(1) i16, @ptrCast(data))[index] = @intFromFloat(std.math.clamp(@round(v * int16_scale), std.math.minInt(i16), std.math.maxInt(i16))),
        .int24in32 => @as([*]align(1) i32, @ptrCast(data))[index] = int24(v) << int24_shift,
        .int32 => @as([*]align(1) i32, @ptrCast(data))[index] = @intFromFloat(std.math.clamp(@round(@as(f64, v) * int32_scale), std.math.minInt(i32), std.math.maxInt(i32))),
        .int24packed => {
            const sample: u32 = @bitCast(int24(v));
            const at = data + index * 3;
            at[0] = @truncate(sample);
            at[1] = @truncate(sample >> 8);
            at[2] = @truncate(sample >> 16);
        },
        .float32 => @as([*]align(1) f32, @ptrCast(data))[index] = v,
    }
    return clipped;
}

fn int24(v: f32) i32 {
    return @intFromFloat(std.math.clamp(@round(v * int24_scale), -int24_scale, int24_scale - 1));
}

pub fn copySample(from: Kind, source: [*]const u8, to: Kind, dest: [*]u8, index: usize) void {
    if (from == .int24in32 and to == .int32) {
        @as([*]align(1) i32, @ptrCast(dest))[index] = @as([*]align(1) const i32, @ptrCast(source))[index];
        return;
    }
    if (from == .int24in32 and to == .int24packed) {
        const word: u32 = @bitCast(@as([*]align(1) const i32, @ptrCast(source))[index]);
        const at = dest + index * 3;
        at[0] = @truncate(word >> 8);
        at[1] = @truncate(word >> 16);
        at[2] = @truncate(word >> 24);
        return;
    }
    _ = write(to, dest, index, read(from, source, index));
}
