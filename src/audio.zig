const std = @import("std");
const zaudio = @import("zaudio");
const instrument = @import("instrument.zig");
const Instrument = instrument.Instrument;
const Event = instrument.Event;
const data = @import("data.zig");

pub const TrackPlayback = struct {
    items: []Event,
    next: usize = 0,
    // By value: the impl is heap-allocated, so this stays valid even if instrument_map rehashes
    instrument: Instrument,

    // Lives in the data.Track; read live so mixer changes apply mid-playback
    mix: *const data.TrackMix,
    // Gain applied at the end of the last buffer (audio thread only), for ramping
    last_gain: f32,

    pub fn init(project: *data.Project, track: *data.Track, allocator: std.mem.Allocator) !TrackPlayback {
        var events: std.ArrayList(Event) = .empty;

        const steps_per_measure = project.time_signature.stepsPerMeasure(project.steps_per_quarter);

        for (track.clips.items) |clip| {
            const clip_start = clip.start * steps_per_measure; // if start is in measures

            for (clip.parent.notes.items) |note| {
                const range = clip.visibleRange(note, steps_per_measure) orelse continue;

                try events.append(allocator, .{
                    .sample = stepToSample(clip_start + range.start, project.tempo, project.steps_per_quarter, project.SR),
                    .kind = .on,
                    .pitch = note.pitch,
                    .velocity = note.velocity,
                });
                try events.append(allocator, .{
                    .sample = stepToSample(clip_start + range.end, project.tempo, project.steps_per_quarter, project.SR),
                    .kind = .off,
                    .pitch = note.pitch,
                    .velocity = note.velocity,
                });
            }
        }

        std.debug.print("Events: {}\n", .{events.items.len});

        std.mem.sort(Event, events.items, {}, eventLessThan);
        return .{
            .instrument = project.instrument_map.get(track.instrument_id).?,
            .items = try events.toOwnedSlice(allocator),
            .mix = &track.mix,
            .last_gain = track.mix.gain.load(.monotonic),
        };
    }

    pub fn deinit(list: *TrackPlayback, alloc: std.mem.Allocator) void {
        alloc.free(list.items);
        alloc.destroy(list);
    }
};

pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator, // owns `tracks` and every `events` slice
    tracks: []TrackPlayback,
    start_sample: u64, // playback begins here
    // tempo: f64,
    // steps_per_beat: u32,

    pub fn init(allocator: std.mem.Allocator, project: *data.Project) !*Snapshot {
        var arena = std.heap.ArenaAllocator.init(allocator);
        var alloc = arena.allocator();
        const tracks = try alloc.alloc(TrackPlayback, project.track_map.count());

        const start_sample = startSample(project);
        var iter = project.track_map.valueIterator();
        var i: usize = 0;
        while (iter.next()) |val| : (i += 1) {
            tracks[i] = try TrackPlayback.init(project, val.*, alloc);
            tracks[i].next = firstEventAtOrAfter(tracks[i].items, start_sample);
        }
        const snap = try alloc.create(Snapshot);
        snap.* = .{
            .arena = arena,
            .tracks = tracks,
            .start_sample = start_sample,
            // .tempo = tempo,
            // .steps_per_beat = steps_per_beat,
        };
        return snap;
    }

    pub fn deinit(self: *Snapshot) void {
        self.arena.deinit();
    }
};

pub const AudioStatus = struct {
    pub const no_seek = std.math.maxInt(u64);

    playing: std.atomic.Value(bool) = .init(false),
    playhead_sample: std.atomic.Value(u64) = .init(0), // audio -> UI

    seek_request: std.atomic.Value(u64) = .init(no_seek),
};

const MAX_FRAMES = 4096;
const MAX_CHANNELS = 8;

pub const Engine = struct {
    // Handoff slots (touched by several threads)
    pending: std.atomic.Value(?*Snapshot) = .init(null), // UI → audio
    retired: std.atomic.Value(?*Snapshot) = .init(null), // audio → cleanup
    status: AudioStatus = .{},

    sample_rate: u32 = 0,
    channels: u32 = 0,

    // Only the audio thread touches these
    current: ?*Snapshot = null,
    n0: u64 = 0,
    limiter_gain: f32 = 1,

    scratch: [MAX_FRAMES * MAX_CHANNELS]f32 = undefined,
};

fn eventLessThan(_: void, a: Event, b: Event) bool {
    if (a.sample != b.sample) return a.sample < b.sample;

    // Same sample: note-offs first, so a note ending where the next same-pitch note starts doesn't cut it
    return @intFromEnum(a.kind) < @intFromEnum(b.kind);
}

pub fn startSample(project: *const data.Project) u64 {
    return stepToSample(project.startStep(), project.tempo, project.steps_per_quarter, project.SR);
}

fn stepToSample(step: u64, bpm: f64, steps_per_quarter: u32, sample_rate: u32) u64 {
    const k: f64 = @floatFromInt(step);
    const fs: f64 = @floatFromInt(sample_rate);
    const spb: f64 = @floatFromInt(steps_per_quarter);
    return @intFromFloat(@round(60.0 * fs * k / (bpm * spb)));
}

fn firstEventAtOrAfter(events: []const Event, n: u64) usize {
    // Binary search through events to find first event after
    var lo: usize = 0;
    var hi: usize = events.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (events[mid].sample < n) lo = mid + 1 else hi = mid;
    }
    return lo;
}

pub fn audioCallback(
    device: *zaudio.Device,
    output: ?*anyopaque,
    _: ?*const anyopaque,
    frame_count: u32,
) callconv(.c) void {
    const engine: *Engine = @ptrCast(@alignCast(device.getUserData().?));
    const channels = device.getPlaybackChannels();
    const out: [*]f32 = @ptrCast(@alignCast(output.?));
    // const buf = out[0 .. frame_count * channels];

    // Get new event list
    if (engine.retired.load(.acquire) == null) {
        if (engine.pending.swap(null, .acq_rel)) |new| {
            if (engine.current) |old| engine.retired.store(old, .release);
            engine.current = new;
            engine.n0 = new.start_sample;
            if (engine.current) |list| {
                for (list.tracks) |*t| t.instrument.allNotesOff();
            }
        }
    }

    const target = engine.status.seek_request.swap(AudioStatus.no_seek, .monotonic);
    if (target != AudioStatus.no_seek) {
        engine.n0 = target;
        if (engine.current) |list| {
            for (list.tracks) |*t| {
                t.next = firstEventAtOrAfter(t.items, target);
            }
        }
        if (engine.current) |list| {
            for (list.tracks) |*t| t.instrument.allNotesOff();
        }
        engine.status.playhead_sample.store(target, .monotonic);
    }

    const list = engine.current orelse return; //synth.render(buf, channels);
    if (!engine.status.playing.load(.acquire)) return; //synth.render(buf, channels);

    const any_solo = for (list.tracks) |t| {
        if (t.mix.solo.load(.monotonic)) break true;
    } else false;

    // Fire every event inside [n0, n0 + N)
    const n0 = engine.n0;
    const N: u64 = frame_count;

    for (list.tracks) |*t| {
        const scratch = engine.scratch[0 .. frame_count * channels];
        @memset(scratch, 0);
        renderTrack(t, scratch, n0, frame_count, channels); // your scheduler loop, using t.next and t.instrument

        const audible = if (any_solo) t.mix.solo.load(.monotonic) else !t.mix.mute.load(.monotonic);
        const target_gain: f32 = if (audible) t.mix.gain.load(.monotonic) else 0;

        // Ramp from last buffer's gain to avoid clicks when the fader/mute changes
        const start_gain = t.last_gain;
        t.last_gain = target_gain;
        if (start_gain == 0 and target_gain == 0) continue;

        const step = (target_gain - start_gain) / @as(f32, @floatFromInt(frame_count));
        for (0..frame_count) |f| {
            const g = start_gain + step * @as(f32, @floatFromInt(f + 1));
            for (0..channels) |c| {
                const i = f * channels + c;
                out[i] += scratch[i] * g;
            }
        }
    }

    // To prevent popping and whatnot
    limitMaster(engine, out[0 .. frame_count * channels], channels);

    engine.n0 += N;

    engine.status.playhead_sample.store(engine.n0, .monotonic);
}

const LIMITER_CEILING: f32 = 0.98;
const LIMITER_RELEASE_SECONDS: f32 = 0.15;

fn limitMaster(engine: *Engine, buf: []f32, channels: u32) void {
    const sr: f32 = @floatFromInt(if (engine.sample_rate != 0) engine.sample_rate else 48000);
    const release_k = 1.0 - @exp(-1.0 / (LIMITER_RELEASE_SECONDS * sr));
    var gain = engine.limiter_gain;

    var f: usize = 0;
    while (f * channels < buf.len) : (f += 1) {
        const frame = buf[f * channels ..][0..channels];
        var peak: f32 = 0;
        for (frame) |x| peak = @max(peak, @abs(x));

        gain += (1.0 - gain) * release_k;
        if (peak * gain > LIMITER_CEILING) gain = LIMITER_CEILING / peak;

        for (frame) |*x| x.* *= gain;
    }
    engine.limiter_gain = gain;
}

fn renderTrack(track: *TrackPlayback, buf: []f32, n0: usize, N: usize, channels: u32) void {
    var pos: usize = 0; // in frames
    while (track.next < track.items.len and track.items[track.next].sample < n0 + N) : (track.next += 1) {
        const ev = track.items[track.next];
        const off: usize = if (ev.sample > n0) @intCast(ev.sample - n0) else 0;

        track.instrument.render(buf[pos * channels .. off * channels], channels);
        pos = off;

        switch (ev.kind) {
            .on => track.instrument.noteOn(ev.pitch, ev.velocity),
            .off => track.instrument.noteOff(ev.pitch),
        }
    }
    track.instrument.render(buf[pos * channels ..], channels);
}
