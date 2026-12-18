const std = @import("std");

const Sound = enum { kick, snare, rim, clap, closed_hat, open_hat, tom, crash, ride };

const Voice = struct {
    active: bool = false,
    sound: Sound = .kick,
    t: f32 = 0, // seconds since the hit
    velocity: f32 = 0,
    phase: f32 = 0, // 0..1, for tonal parts
    base_hz: f32 = 0, // toms
    choke: f32 = 1, // fades to 0 once choked
    choking: bool = false,
    // Filter state
    hp_x: f32 = 0,
    hp_y: f32 = 0,
    lp_y: f32 = 0,
};

pub const Synth = struct {
    pub const kind = "drums";
    pub const label = "Drums";

    voices: [16]Voice = @splat(.{}),
    sample_rate: f32,
    dt: f32,
    noise_state: u32 = 0x9e3779b9,
    choke_k: f32,

    pub fn init(sample_rate: f32) Synth {
        return .{
            .sample_rate = sample_rate,
            .dt = 1.0 / sample_rate,
            .choke_k = @exp(-1.0 / (0.004 * sample_rate)), // ~4 ms fade
        };
    }

    pub fn noteOn(self: *Synth, pitch: u8, velocity: f32) void {
        const sound, const base_hz = soundFor(pitch);

        // Closed/pedal hats cut off a ringing open hat
        if (sound == .closed_hat) {
            for (&self.voices) |*v| {
                if (v.active and v.sound == .open_hat) v.choking = true;
            }
        }

        const v = self.pickVoice();
        v.* = .{
            .active = true,
            .sound = sound,
            .velocity = velocity,
            .base_hz = base_hz,
        };
    }

    pub fn noteOff(self: *Synth, pitch: u8) void {
        _ = self;
        _ = pitch;
    }

    pub fn allNotesOff(self: *Synth) void {
        for (&self.voices) |*v| {
            if (v.active) v.choking = true;
        }
    }

    pub fn reset(self: *Synth) void {
        _ = self;
    }

    pub fn render(self: *Synth, out: []f32, channels: usize) void {
        const frames = out.len / channels;
        for (0..frames) |i| {
            var sum: f32 = 0;
            for (&self.voices) |*v| {
                if (!v.active) continue;
                sum += self.sample(v) * v.velocity * v.choke;
                v.t += self.dt;
                if (v.choking) v.choke *= self.choke_k;
                if (v.t >= duration(v.sound) or v.choke < 1e-4) v.active = false;
            }
            const s = std.math.clamp(sum * 0.5, -1, 1);
            for (out[i * channels ..][0..channels]) |*o| o.* = s;
        }
    }

    pub fn deinit(self: *Synth, alloc: std.mem.Allocator) void {
        _ = self;
        _ = alloc;
    }

    fn sample(self: *Synth, v: *Voice) f32 {
        const t = v.t;
        return switch (v.sound) {
            .kick => blk: {
                // Pitch sweeps 150 -> 50 Hz, plus a short click
                const hz = 50 + 100 * @exp(-t / 0.03);
                const body = self.osc(v, hz) * @exp(-t / 0.25);
                const click = self.noise() * @exp(-t / 0.003) * 0.3;
                break :blk body + click;
            },
            .snare => blk: {
                const tone = self.osc(v, 185) * @exp(-t / 0.08) * 0.5;
                const rattle = self.highpass(v, self.noise(), 1500) * @exp(-t / 0.12) * 0.8;
                break :blk tone + rattle;
            },
            .rim => blk: {
                const tone = self.osc(v, 820) * 0.6;
                const tick = self.highpass(v, self.noise(), 2000) * 0.5;
                break :blk (tone + tick) * @exp(-t / 0.012);
            },
            .clap => blk: {
                // Three quick bursts, then a tail
                const env = if (t < 0.03)
                    @exp(-@mod(t, 0.01) / 0.003)
                else
                    @exp(-(t - 0.03) / 0.12);
                const band = self.lowpass(v, self.highpass(v, self.noise(), 900), 2500);
                break :blk band * env * 1.6;
            },
            .closed_hat => self.highpass(v, self.noise(), 7000) * @exp(-t / 0.03) * 0.6,
            .open_hat => self.highpass(v, self.noise(), 7000) * @exp(-t / 0.3) * 0.5,
            .tom => blk: {
                const hz = v.base_hz * (1 + 0.5 * @exp(-t / 0.05));
                break :blk self.osc(v, hz) * @exp(-t / 0.3) * 0.8;
            },
            .crash => self.highpass(v, self.noise(), 4000) * @exp(-t / 0.9) * 0.45,
            .ride => blk: {
                const ping = self.osc(v, 3150) * @exp(-t / 0.4) * 0.15;
                break :blk self.highpass(v, self.noise(), 6000) * @exp(-t / 0.6) * 0.3 + ping;
            },
        };
    }

    fn osc(self: *Synth, v: *Voice, hz: f32) f32 {
        const s = @sin(2.0 * std.math.pi * v.phase);
        v.phase += hz * self.dt;
        if (v.phase >= 1.0) v.phase -= 1.0;
        return s;
    }

    /// White noise in -1..1 (xorshift32)
    fn noise(self: *Synth) f32 {
        var x = self.noise_state;
        x ^= x << 13;
        x ^= x >> 17;
        x ^= x << 5;
        self.noise_state = x;
        return @as(f32, @floatFromInt(x)) / 2147483648.0 - 1.0;
    }

    fn highpass(self: *Synth, v: *Voice, x: f32, cutoff: f32) f32 {
        const rc = 1.0 / (2.0 * std.math.pi * cutoff);
        const a = rc / (rc + self.dt);
        v.hp_y = a * (v.hp_y + x - v.hp_x);
        v.hp_x = x;
        return v.hp_y;
    }

    fn lowpass(self: *Synth, v: *Voice, x: f32, cutoff: f32) f32 {
        const rc = 1.0 / (2.0 * std.math.pi * cutoff);
        const a = self.dt / (rc + self.dt);
        v.lp_y += a * (x - v.lp_y);
        return v.lp_y;
    }

    fn pickVoice(self: *Synth) *Voice {
        for (&self.voices) |*v| if (!v.active) return v;
        // All busy: steal the one furthest into its sound
        var best = &self.voices[0];
        for (&self.voices) |*v| {
            if (v.t / duration(v.sound) > best.t / duration(best.sound)) best = v;
        }
        return best;
    }
};

fn duration(sound: Sound) f32 {
    return switch (sound) {
        .kick => 0.8,
        .snare => 0.5,
        .rim => 0.08,
        .clap => 0.6,
        .closed_hat => 0.2,
        .open_hat => 1.2,
        .tom => 1.0,
        .crash => 3.0,
        .ride => 2.0,
    };
}

/// Sound for a MIDI pitch, and the base frequency for toms
fn soundFor(pitch: u8) struct { Sound, f32 } {
    const tom_hz = @max(60.0, midiToHz(pitch));
    return switch (pitch) {
        35, 36 => .{ .kick, 0 },
        37 => .{ .rim, 0 },
        38, 40 => .{ .snare, 0 },
        39 => .{ .clap, 0 },
        41, 43, 45, 47, 48, 50 => .{ .tom, tom_hz },
        42, 44 => .{ .closed_hat, 0 },
        46 => .{ .open_hat, 0 },
        49, 52, 55, 57 => .{ .crash, 0 },
        51, 53, 59 => .{ .ride, 0 },
        else => switch (pitch % 12) {
            0 => .{ .kick, 0 },
            1 => .{ .rim, 0 },
            2, 4 => .{ .snare, 0 },
            3 => .{ .clap, 0 },
            6, 8 => .{ .closed_hat, 0 },
            10 => .{ .open_hat, 0 },
            else => .{ .tom, tom_hz }, // F, G, A, B
        },
    };
}

fn midiToHz(p: u8) f32 {
    return 440.0 * @exp2((@as(f32, @floatFromInt(p)) - 69.0) / 12.0);
}
