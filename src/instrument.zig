const std = @import("std");

const Voice = struct {
    active: bool = false,
    pitch: u8 = 0,
    phase: f32 = 0, // 0..1
    inc: f32 = 0, // f / fs
    amp: f32 = 0, // current envelope level
    target: f32 = 0, // velocity while held
};

pub const Event = struct {
    sample: u64,   // absolute position
    kind: enum { off, on },
    pitch: u7,
    velocity: f32,
};


/// Single-producer / single-consumer lock-free ring buffer.
/// One thread calls `push`, the audio thread calls `pop`.
pub fn Queue(comptime T: type, comptime capacity: usize) type {
    comptime std.debug.assert(std.math.isPowerOfTwo(capacity));
    return struct {
        buf: [capacity]T = undefined,
        head: std.atomic.Value(usize) = .init(0), // written by consumer
        tail: std.atomic.Value(usize) = .init(0), // written by producer

        /// Returns false if the queue is full (event dropped).
        pub fn push(q: *@This(), item: T) bool {
            const t = q.tail.load(.monotonic);
            if (t -% q.head.load(.acquire) == capacity) return false;
            q.buf[t % capacity] = item;
            q.tail.store(t +% 1, .release);
            return true;
        }

        pub fn pop(q: *@This()) ?T {
            const h = q.head.load(.monotonic);
            if (h == q.tail.load(.acquire)) return null;
            const item = q.buf[h % capacity];
            q.head.store(h +% 1, .release);
            return item;
        }
    };
}

pub const Synth = struct {
    voices: [16]Voice = @splat(.{}),
    sample_rate: f32,
    k_attack: f32, // envelope coefficients
    k_release: f32,
    events: Queue(Event, 256) = .{},

    push_mutex: std.Io.Mutex = .init,

    pub fn init(sample_rate: f32) Synth {
        return .{
            .sample_rate = sample_rate,
            .k_attack = coeff(0.005, sample_rate), // 5 ms
            .k_release = coeff(0.150, sample_rate), // 150 ms
        };
    }

    // ---- Safe to call from any ONE other thread (e.g. UI) ----------------
    pub fn sendNoteOn(self: *Synth, pitch: u8, velocity: f32) void {
        _ = self.events.push(.{ .pitch = pitch, .velocity = std.math.clamp(velocity, 0.001, 1.0) });
    }

    pub fn sendNoteOff(self: *Synth, pitch: u8) void {
        _ = self.events.push(.{ .pitch = pitch, .velocity = 0 });
    }

    // ---- Audio thread only -----------------------------------------------

    pub fn noteOn(self: *Synth, pitch: u8, velocity: f32) void {
        const v = self.pickVoice(pitch);
        // Keep amp and phase so a retriggered/stolen voice doesn't click.
        v.active = true;
        v.pitch = pitch;
        v.inc = midiToHz(pitch) / self.sample_rate;
        v.target = velocity;
    }

    pub fn noteOff(self: *Synth, pitch: u8) void {
        for (&self.voices) |*v| {
            if (v.active and v.pitch == pitch and v.target > 0) {
                v.target = 0; // release; voice frees itself once silent
            }
        }
    }

    pub fn allNotesOff(self: *Synth) void {
        for (&self.voices) |*v| {
            if (v.active){
                v.target = 0;
            }
        }
    }

    /// Renders into an interleaved buffer of `out.len / channels` frames.
    /// Overwrites `out` (no need to zero it first).
    pub fn render(self: *Synth, out: []f32, channels: usize) void {
        while (self.events.pop()) |e| {
            if (e.velocity > 0) self.noteOn(e.pitch, e.velocity) else self.noteOff(e.pitch);
        }

        const frames = out.len / channels;
        for (0..frames) |i| {
            var sum: f32 = 0;
            for (&self.voices) |*v| {
                if (!v.active) continue;
                const k = if (v.target > v.amp) self.k_attack else self.k_release;
                v.amp += (v.target - v.amp) * k;
                sum += @sin(2.0 * std.math.pi * v.phase) * v.amp;
                v.phase += v.inc;
                if (v.phase >= 1.0) v.phase -= 1.0;
                if (v.target == 0 and v.amp < 1e-4) v.active = false;
            }
            const s = sum * 0.2; // headroom so chords don't clip
            for (out[i * channels ..][0..channels]) |*o| o.* = s;
        }
    }

    fn pickVoice(self: *Synth, pitch: u8) *Voice {
        // 1. Same pitch already sounding: retrigger it instead of stacking.
        for (&self.voices) |*v| if (v.active and v.pitch == pitch) return v;
        // 2. A free voice.
        for (&self.voices) |*v| if (!v.active) return v;
        // 3. All busy: steal the quietest.
        var best = &self.voices[0];
        for (&self.voices) |*v| {
            if (v.amp < best.amp) best = v;
        }
        return best;
    }
};

fn coeff(tau_seconds: f32, sample_rate: f32) f32 {
    return 1.0 - @exp(-1.0 / (tau_seconds * sample_rate));
}

fn midiToHz(p: u8) f32 {
    return 440.0 * @exp2((@as(f32, @floatFromInt(p)) - 69.0) / 12.0);
}
