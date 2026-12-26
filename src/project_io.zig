const std = @import("std");
const noteself = @import("noteself");
const data = @import("data.zig");
const instrument = @import("instrument.zig");
const Instrument = instrument.Instrument;

const registry = @import("instruments/registry.zig");

pub const FORMAT_VERSION: u32 = 1;

pub const createInstrument = registry.create;

const SavedColor = struct { r: u8, g: u8, b: u8, a: u8 };

const SavedClip = struct {
    id: data.ClipId,
    name: []const u8,
    color: SavedColor,
    notes: []const data.Note,
};

const SavedInstance = struct {
    clip: data.ClipId,
    start: u32,
    duration: u32,
    offset: i32 = 0, // absent in older files
};

const SavedTrack = struct {
    instrument: []const u8,
    volume: f32,
    pan: f32,
    mute: bool,
    solo: bool,
    clips: []const SavedInstance,
};

const SavedProject = struct {
    version: u32,
    tempo: f64,
    time_signature: data.TimeSignature,
    steps_per_quarter: u32,
    start_measure: u32 = 0, // absent in older files
    clips: []const SavedClip,
    /// In arrangement order
    tracks: []const SavedTrack,
};

pub fn save(gpa: std.mem.Allocator, io: std.Io, project: *const data.Project, order: []const data.TrackId, path: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Clips, by id so the file is stable
    var clips: std.ArrayList(SavedClip) = .empty;
    var id: data.ClipId = 1;
    while (id <= project.largest_clipid) : (id += 1) {
        const clip = project.clip_map.get(id) orelse continue;
        const c = clip.style.color;
        try clips.append(arena, .{
            .id = id,
            .name = clip.name,
            .color = .{ .r = c.r, .g = c.g, .b = c.b, .a = c.a },
            .notes = clip.notes.items,
        });
    }

    const tracks = try arena.alloc(SavedTrack, order.len);
    for (order, tracks) |track_id, *out| {
        const track = project.track_map.get(track_id) orelse return error.TrackNotFound;
        const inst = project.instrument_map.get(track.instrument_id) orelse return error.InstrumentNotFound;

        const instances = try arena.alloc(SavedInstance, track.clips.items.len);
        for (track.clips.items, instances) |ci, *si| {
            si.* = .{ .clip = ci.parent.id, .start = ci.start, .duration = ci.duration, .offset = ci.offset };
        }

        out.* = .{
            .instrument = inst.kind,
            .volume = track.volume,
            .pan = track.pan,
            .mute = track.mix.mute.load(.monotonic),
            .solo = track.mix.solo.load(.monotonic),
            .clips = instances,
        };
    }

    const saved: SavedProject = .{
        .version = FORMAT_VERSION,
        .tempo = project.tempo,
        .time_signature = project.time_signature,
        .steps_per_quarter = project.steps_per_quarter,
        .start_measure = project.start_measure,
        .clips = clips.items,
        .tracks = tracks,
    };

    var file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var w = file.writer(io, &buf);
    try std.json.Stringify.value(saved, .{ .whitespace = .indent_2 }, &w.interface);
    try w.end();
}

// ---------------------------------------------------------------- load

pub const Loaded = struct {
    project: data.Project,
    /// Track arrangement order, owned by the allocator passed to `load`
    order: []data.TrackId,
};

/// Reads a project saved by `save`. The returned project has no audio engine set.
pub fn load(gpa: std.mem.Allocator, io: std.Io, path: []const u8, sample_rate: u32) !Loaded {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 * 1024 * 1024));
    defer gpa.free(bytes);

    const parsed = try std.json.parseFromSlice(SavedProject, gpa, bytes, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const saved = parsed.value;

    if (saved.version > FORMAT_VERSION) return error.UnsupportedVersion;
    const ts = saved.time_signature;
    if (saved.tempo <= 0 or saved.steps_per_quarter == 0 or
        ts.per_measure == 0 or ts.per_measure > 19 or
        !(ts.note == 1 or ts.note == 2 or ts.note == 4 or ts.note == 8 or ts.note == 16))
        return error.InvalidProject;

    var project = data.Project.init(gpa);
    project.SR = sample_rate;
    errdefer project.deinit(gpa);

    project.tempo = saved.tempo;
    project.time_signature = ts;
    project.steps_per_quarter = saved.steps_per_quarter;
    project.start_measure = @min(saved.start_measure, data.MAX_START_MEASURE);

    for (saved.clips) |sc| {
        if (sc.id == 0) return error.InvalidProject;
        const slot = try project.clip_map.getOrPut(sc.id);
        if (slot.found_existing) return error.InvalidProject;
        errdefer _ = project.clip_map.remove(sc.id);

        const clip = try data.MidiClip.init(gpa, .{ .color = .{ .r = sc.color.r, .g = sc.color.g, .b = sc.color.b, .a = sc.color.a } });
        errdefer clip.deinit(gpa);
        const name = try gpa.dupe(u8, sc.name);
        gpa.free(clip.name);
        clip.name = name;
        try clip.notes.appendSlice(gpa, sc.notes);
        std.sort.block(data.Note, clip.notes.items, {}, noteLessThan);

        clip.id = sc.id;
        slot.value_ptr.* = clip;
        project.largest_clipid = @max(project.largest_clipid, sc.id);
    }

    var order: std.ArrayList(data.TrackId) = .empty;
    errdefer order.deinit(gpa);

    for (saved.tracks) |st| {
        const inst = try createInstrument(gpa, st.instrument, @floatFromInt(sample_rate));
        const inst_id = project.addInstrument(gpa, inst) catch |err| {
            inst.deinit(gpa);
            return err;
        };

        const track = try data.Track.init(gpa, inst_id);
        {
            errdefer track.deinit(gpa);
            for (st.clips) |si| {
                const parent = project.clip_map.get(si.clip) orelse return error.InvalidProject;
                _ = try track.addClipInstance(gpa, .{ .start = si.start, .duration = si.duration, .offset = si.offset, .parent = parent });
            }
            track.pan = std.math.clamp(st.pan, -1, 1);
            track.setVolume(st.volume);
            track.mix.mute.store(st.mute, .monotonic);
            track.mix.solo.store(st.solo, .monotonic);
            _ = try project.addTrack(gpa, track);
        }
        try order.append(gpa, track.id);
    }

    return .{ .project = project, .order = try order.toOwnedSlice(gpa) };
}

fn noteLessThan(_: void, a: data.Note, b: data.Note) bool {
    return a.start < b.start;
}

// ---------------------------------------------------------------- MIDI export

const TimedEvent = noteself.smf.TimedEvent;

const META_TRACK_NAME: u7 = 0x03;
const META_TEMPO: u7 = 0x51;
const META_TIME_SIGNATURE: u7 = 0x58;

/// Writes `project` as a format 1 Standard MIDI File: a conductor track with
/// tempo and time signature, then one track per project track in `order`.
pub fn exportMidi(gpa: std.mem.Allocator, io: std.Io, project: *const data.Project, order: []const data.TrackId, path: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const tracks = try arena.alloc([]const TimedEvent, order.len + 1);

    // Conductor track
    {
        const us_per_quarter: u24 = @intFromFloat(std.math.clamp(@round(60_000_000.0 / project.tempo), 1, std.math.maxInt(u24)));
        const tempo_bytes = try arena.alloc(u8, 3);
        std.mem.writeInt(u24, tempo_bytes[0..3], us_per_quarter, .big);

        const ts = project.time_signature;
        const ts_bytes = try arena.dupe(u8, &.{
            @intCast(ts.per_measure),
            @intCast(std.math.log2_int(u32, ts.note)),
            24, // MIDI clocks per metronome click
            8, // 32nd notes per quarter
        });

        tracks[0] = try arena.dupe(TimedEvent, &.{
            .{ .tick = 0, .event = .{ .meta = .{ .kind = META_TEMPO, .data = tempo_bytes } } },
            .{ .tick = 0, .event = .{ .meta = .{ .kind = META_TIME_SIGNATURE, .data = ts_bytes } } },
            .{ .tick = 0, .event = .{ .meta = noteself.smf.Meta.end_of_track } },
        });
    }

    const steps_per_measure = project.time_signature.stepsPerMeasure(project.steps_per_quarter);

    var melodic_count: usize = 0;
    for (order, 0..) |track_id, idx| {
        const track = project.track_map.get(track_id) orelse return error.TrackNotFound;
        // Channel 10 (index 9) is percussion in General MIDI: drums go there, nothing else does
        const is_drums = if (project.instrument_map.get(track.instrument_id)) |inst| std.mem.eql(u8, inst.kind, DRUM_INSTRUMENT) else false;
        const channel: u4 = if (is_drums) GM_DRUM_CHANNEL else blk: {
            const ch_raw: u4 = @intCast(melodic_count % 15);
            melodic_count += 1;
            break :blk if (ch_raw >= GM_DRUM_CHANNEL) ch_raw + 1 else ch_raw;
        };

        var events: std.ArrayList(TimedEvent) = .empty;

        const kind = if (project.instrument_map.get(track.instrument_id)) |inst| inst.kind else "track";
        const name = try std.fmt.allocPrint(arena, "Track {} ({s})", .{ idx + 1, kind });
        try events.append(arena, .{ .tick = 0, .event = .{ .meta = .{ .kind = META_TRACK_NAME, .data = name } } });

        var last_tick: u64 = 0;
        // Same expansion as audio.TrackPlayback: instances start/last in measures
        for (track.clips.items) |clip| {
            const clip_start = @as(u64, clip.start) * steps_per_measure;

            for (clip.parent.notes.items) |note| {
                const range = clip.visibleRange(note, steps_per_measure) orelse continue;
                const vel: u7 = @intFromFloat(std.math.clamp(@round(note.velocity * 127.0), 1, 127));

                const on_tick = stepToTick(clip_start + range.start, project.steps_per_quarter);
                const off_tick = stepToTick(clip_start + range.end, project.steps_per_quarter);
                try events.append(arena, .{ .tick = on_tick, .event = .{ .midi = .{
                    .channel = channel,
                    .message = .{ .note_on = .{ .key = note.pitch, .velocity = vel } },
                } } });
                try events.append(arena, .{ .tick = off_tick, .event = .{ .midi = .{
                    .channel = channel,
                    .message = .{ .note_off = .{ .key = note.pitch, .velocity = 64 } },
                } } });
                last_tick = @max(last_tick, off_tick);
            }
        }

        // Stable sort keeps the track name first
        std.sort.block(TimedEvent, events.items, {}, timedLessThan);
        try events.append(arena, .{ .tick = last_tick, .event = .{ .meta = noteself.smf.Meta.end_of_track } });
        tracks[idx + 1] = events.items;
    }

    const header: noteself.smf.Header = .{
        .format = .simultaneous,
        .timing = .{ .metrical = @intCast(data.PPQ) },
    };

    var file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var w = file.writer(io, &buf);
    try noteself.smf.writeSource(header, noteself.smf.TimedSliceSource{ .items = tracks }, &w.interface, .{});
    try w.end();
}

fn stepToTick(step: u64, steps_per_quarter: u32) u64 {
    return (step * data.PPQ + steps_per_quarter / 2) / steps_per_quarter;
}

fn isNoteOff(e: TimedEvent) bool {
    return switch (e.event) {
        .midi => |m| m.message == .note_off,
        else => false,
    };
}

/// By tick; at equal ticks note-offs go first so back-to-back notes of the same
/// pitch don't cut each other off.
fn timedLessThan(_: void, a: TimedEvent, b: TimedEvent) bool {
    if (a.tick != b.tick) return a.tick < b.tick;
    return isNoteOff(a) and !isNoteOff(b);
}

const IMPORT_INSTRUMENT = "sine";
const DRUM_INSTRUMENT = "drums";

// Channel 10
const GM_DRUM_CHANNEL: u4 = 9;

const IMPORT_COLORS = [_]SavedColor{
    .{ .r = 110, .g = 190, .b = 255, .a = 255 },
    .{ .r = 255, .g = 140, .b = 110, .a = 255 },
    .{ .r = 140, .g = 220, .b = 120, .a = 255 },
    .{ .r = 230, .g = 200, .b = 90, .a = 255 },
    .{ .r = 200, .g = 130, .b = 240, .a = 255 },
    .{ .r = 100, .g = 220, .b = 210, .a = 255 },
    .{ .r = 245, .g = 120, .b = 180, .a = 255 },
    .{ .r = 180, .g = 180, .b = 190, .a = 255 },
};

const ActiveNote = struct { tick: u64, velocity: f32 };

pub fn importMidi(gpa: std.mem.Allocator, io: std.Io, path: []const u8, sample_rate: u32) !Loaded {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 * 1024 * 1024));
    defer gpa.free(bytes);

    const file = try noteself.File.parse(bytes);
    try file.validate();

    const division: u64 = switch (file.header.timing) {
        .metrical => |d| d,
        .timecode => return error.UnsupportedMidiTiming,
    };
    if (division == 0) return error.InvalidMidi;

    var project = data.Project.init(gpa);
    project.SR = sample_rate;
    errdefer project.deinit(gpa);

    var order: std.ArrayList(data.TrackId) = .empty;
    errdefer order.deinit(gpa);

    // Pass 1: tempo and time signature
    {
        var have_tempo = false;
        var have_ts = false;
        var tracks = file.tracks();
        while (try tracks.next()) |track| {
            var events = track.events();
            while (try events.next()) |e| switch (e.kind) {
                .meta => |m| {
                    if (!have_tempo) if (m.tempo()) |us| {
                        project.tempo = std.math.clamp(@round(60_000_000.0 / @as(f64, @floatFromInt(us))), 1, 500);
                        have_tempo = true;
                    };
                    if (!have_ts and m.kind == META_TIME_SIGNATURE and m.data.len >= 2) {
                        have_ts = true;
                        const nn = m.data[0];
                        const dd = m.data[1];
                        if (nn >= 1 and nn <= 19 and dd <= 4) {
                            project.time_signature = .{ .per_measure = nn, .note = @as(u32, 1) << @intCast(dd) };
                        }
                    }
                },
                else => {},
            };
        }
    }

    const spq: u64 = project.steps_per_quarter;
    const steps_per_measure: u64 = project.time_signature.stepsPerMeasure(project.steps_per_quarter);

    // Pass 2: notes
    var tracks = file.tracks();
    var track_index: usize = 0;
    while (try tracks.next()) |track| : (track_index += 1) {
        var notes: [16]std.ArrayList(data.Note) = @splat(.empty);
        defer for (&notes) |*n| n.deinit(gpa);
        var active: [16][128]?ActiveNote = @splat(@splat(null));
        var track_name: ?[]const u8 = null;
        var last_tick: u64 = 0;

        var cursor = track.openCursor();
        while (try cursor.next()) |e| {
            last_tick = e.tick;
            switch (e.event) {
                .meta => |m| if (m.kind == META_TRACK_NAME and track_name == null and m.data.len > 0) {
                    track_name = m.data;
                },
                .midi => |c| switch (c.message) {
                    .note_on => |n| {
                        // A repeated note-on for a held key ends the held note first
                        try closeNote(gpa, &notes[c.channel], &active[c.channel][n.key], n.key, e.tick, division, spq);
                        if (n.velocity != 0) {
                            active[c.channel][n.key] = .{ .tick = e.tick, .velocity = @as(f32, @floatFromInt(n.velocity)) / 127.0 };
                        }
                    },
                    .note_off => |n| try closeNote(gpa, &notes[c.channel], &active[c.channel][n.key], n.key, e.tick, division, spq),
                    else => {},
                },
                else => {},
            }
        }
        // Notes never released end with the track
        for (&active, 0..) |*keys, ch| {
            for (keys, 0..) |*slot, key| {
                try closeNote(gpa, &notes[ch], slot, @intCast(key), last_tick, division, spq);
            }
        }

        var channels_used: usize = 0;
        for (notes) |n| {
            if (n.items.len > 0) channels_used += 1;
        }

        for (&notes, 0..) |*channel_notes, ch| {
            if (channel_notes.items.len == 0) continue;
            std.sort.block(data.Note, channel_notes.items, {}, noteLessThan);

            var end_step: u64 = 0;
            for (channel_notes.items) |n| end_step = @max(end_step, n.end());

            // Clip
            const color = IMPORT_COLORS[order.items.len % IMPORT_COLORS.len];
            const clip = try data.MidiClip.init(gpa, .{ .color = .{ .r = color.r, .g = color.g, .b = color.b, .a = color.a } });
            {
                errdefer clip.deinit(gpa);
                const name = if (track_name) |tn|
                    (if (channels_used > 1)
                        try std.fmt.allocPrint(gpa, "{s} (ch {})", .{ tn, ch + 1 })
                    else
                        try gpa.dupe(u8, tn))
                else
                    try std.fmt.allocPrint(gpa, "Track {} ch {}", .{ track_index + 1, ch + 1 });
                gpa.free(clip.name);
                clip.name = name;
                try clip.notes.appendSlice(gpa, channel_notes.items);
                _ = try project.addClip(gpa, clip);
            }

            // Track playing the clip from the start
            const inst_kind = if (ch == GM_DRUM_CHANNEL) DRUM_INSTRUMENT else IMPORT_INSTRUMENT;
            const inst = try createInstrument(gpa, inst_kind, @floatFromInt(sample_rate));
            const inst_id = project.addInstrument(gpa, inst) catch |err| {
                inst.deinit(gpa);
                return err;
            };
            const t = try data.Track.init(gpa, inst_id);
            {
                errdefer t.deinit(gpa);
                const measures: u32 = @intCast(@max(1, std.math.divCeil(u64, end_step, steps_per_measure) catch unreachable));
                _ = try t.addClipInstance(gpa, .{ .start = 0, .duration = measures, .parent = clip });
                _ = try project.addTrack(gpa, t);
            }
            try order.append(gpa, t.id);
        }
    }

    if (order.items.len == 0) return error.NoNotesInMidi;

    return .{ .project = project, .order = try order.toOwnedSlice(gpa) };
}

fn tickToStep(tick: u64, division: u64, steps_per_quarter: u64) !u32 {
    return std.math.cast(u32, (tick * steps_per_quarter + division / 2) / division) orelse error.MidiTooLong;
}

fn closeNote(
    gpa: std.mem.Allocator,
    notes: *std.ArrayList(data.Note),
    slot: *?ActiveNote,
    key: u7,
    end_tick: u64,
    division: u64,
    steps_per_quarter: u64,
) !void {
    const held = slot.* orelse return;
    slot.* = null;
    const start = try tickToStep(held.tick, division, steps_per_quarter);
    const end = try tickToStep(end_tick, division, steps_per_quarter);
    try notes.append(gpa, .{
        .start = start,
        .duration = @max(1, end -| start), // notes shorter than a step still get one
        .pitch = key,
        .velocity = held.velocity,
    });
}
