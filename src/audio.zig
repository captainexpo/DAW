const std = @import("std");
const zaudio = @import("zaudio");
const instrument = @import("instrument.zig");
const Synth = instrument.Synth;
const Event = instrument.Event;
const data = @import("data.zig");

pub var synth: Synth = undefined;

const EventList = struct { items: []Event };

pub const AudioStatus = struct {
    pub const no_seek = std.math.maxInt(u64);

    playing: std.atomic.Value(bool) = .init(false),
    playhead_sample: std.atomic.Value(u64) = .init(0), // audio -> UI

    seek_request: std.atomic.Value(u64) = .init(no_seek),
};

pub const Engine = struct {
    // Handoff slots (touched by several threads)
    pending: std.atomic.Value(?*EventList) = .init(null), // UI → audio
    retired: std.atomic.Value(?*EventList) = .init(null), // audio → cleanup

    // Only the audio thread touches these
    current: ?*EventList = null,
    n0: u64 = 0,
    next: usize = 0,

    status: AudioStatus = .{},
};

fn eventLessThan(_: void, a: Event, b: Event) bool {
    return a.sample < b.sample;
}

fn stepToSample(step: u64, bpm: f64, steps_per_quarter: u32, sample_rate: u32) u64 {
    const k: f64 = @floatFromInt(step);
    const fs: f64 = @floatFromInt(sample_rate);
    const spb: f64 = @floatFromInt(steps_per_quarter);
    return @intFromFloat(@round(60.0 * fs * k / (bpm * spb)));
}

pub fn buildEventList(project: *data.Project, track: *data.Track, allocator: std.mem.Allocator) !*EventList {
    var events: std.ArrayList(Event) = .empty;

    const steps_per_measure = project.time_signature.stepsPerMeasure(project.steps_per_quarter);

    for (track.clips.items) |clip| {
        const clip_start = clip.start * steps_per_measure; // if start is in measures
        const clip_steps = clip.duration * steps_per_measure;

        for (clip.parent.notes.items) |note| {
            if (note.start >= clip_steps) break; // sorted, so the rest are past the end too
            const rel_end = @min(note.end(), clip_steps);

            try events.append(allocator, .{
                .sample = stepToSample(clip_start + note.start, project.tempo, project.steps_per_quarter, project.SR),
                .kind = .on,
                .pitch = note.pitch,
                .velocity = note.velocity,
            });
            try events.append(allocator, .{
                .sample = stepToSample(clip_start + rel_end, project.tempo, project.steps_per_quarter, project.SR),
                .kind = .off,
                .pitch = note.pitch,
                .velocity = note.velocity,
            });
        }
    }

    std.debug.print("Events: {}\n", .{events.items.len});

    std.mem.sort(Event, events.items, {}, eventLessThan);
    const l: *EventList = try allocator.create(EventList);
    l.items = try events.toOwnedSlice(allocator);
    return l;
}

pub fn freeEventList(list: *EventList, alloc: std.mem.Allocator) void {
    alloc.free(list.items);
    alloc.destroy(list);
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
    const buf = out[0 .. frame_count * channels];

    // 1. Adopt a new event list, restarting from the top
    if (engine.retired.load(.acquire) == null) {
        if (engine.pending.swap(null, .acq_rel)) |new| {
            if (engine.current) |old| engine.retired.store(old, .release);
            engine.current = new;
            engine.n0 = 0;
            engine.next = 0;
            synth.allNotesOff();
        }
    }

    const target = engine.status.seek_request.swap(AudioStatus.no_seek, .monotonic);
    if (target != AudioStatus.no_seek) {
        engine.n0 = target;
        if (engine.current) |list| engine.next = firstEventAtOrAfter(list.items, target);
        synth.allNotesOff();
        engine.status.playhead_sample.store(target, .monotonic);
    }

    // 2. Not playing: just let held notes ring out / stay silent
    const list = engine.current orelse return synth.render(buf, channels);
    if (!engine.status.playing.load(.acquire)) return synth.render(buf, channels);

    // 3. Fire every event inside [n0, n0 + N), rendering up to each one
    const n0 = engine.n0;
    const N: u64 = frame_count;
    var pos: usize = 0; // in frames

    while (engine.next < list.items.len and list.items[engine.next].sample < n0 + N) : (engine.next += 1) {
        const ev = list.items[engine.next];
        const off: usize = if (ev.sample > n0) @intCast(ev.sample - n0) else 0;

        synth.render(buf[pos * channels .. off * channels], channels);
        pos = off;

        switch (ev.kind) {
            .on => synth.noteOn(ev.pitch, ev.velocity),
            .off => synth.noteOff(ev.pitch),
        }
    }
    synth.render(buf[pos * channels ..], channels);

    // 4. Advance the transport
    engine.n0 += N;

    engine.status.playhead_sample.store(engine.n0, .monotonic);
}
